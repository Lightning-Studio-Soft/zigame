//! `zig build fixtures -- <dir>`: write the sample assets (`assets/fixtures.zig`)
//! into a directory — a textured crate GLB, a checker PNG, a two-node glTF and
//! a triangle — for trying mesh and texture import in a project by hand — a
//! `sky.hdr` panorama for an `Environment`'s HDRI sky, and a head with 200 shapes.
//!
//! `zig build fixtures -- --scale <project> [--static N] [--scripted N]
//! [--asset-mb N]`: write the scale scene (`harness/scale_scene.zig`) into an
//! existing project — `scenes/scale.json` with N static cubes and N scripted
//! spheres (10,000 and 500 by default), its script, and N MB of textures the
//! cubes wear (none by default; 45 makes the 50 MB project). What Phase 18's
//! targets are measured on (docs/TESTING.md → "Targets"); CI's bench step
//! builds one.
//!
//! `zig build fixtures -- --crowd <project>`: write the crowd demo
//! (`crowd/demo.zig`, 100,000 units in a valley) as `scenes/crowd.json`
//! (docs/SCALE.md).
//!
//! `zig build fixtures -- --dense <project>`: write the town and forest drawing is
//! measured on (`harness/dense_scene.zig`) as `scenes/dense.json` (from a street) and
//! `scenes/dense_high.json` (from a hill).
//!
//! `zig build fixtures -- --street <project> [--objects N]`: write a street of
//! 100,000 still objects behind the walls of its houses
//! (`harness/street_scene.zig`) as `scenes/street.json`.
//!
//! `zig build fixtures -- --land <project> [--side N]`: write a landscape eight
//! kilometres across with what grows on it (`harness/land_scene.zig`) as
//! `scenes/land.json`; its map is 134 MB, or two bytes for each of N x N samples.
//!
//! `zig build fixtures -- --air <project>`: write the four scenes made of air and
//! sky (`harness/air_scenes.zig`): a street at night, a valley, a church, a cave.
const std = @import("std");
const core = @import("zigame_core");
const fixtures = core.assets.fixtures;
const scale_scene = core.harness.scale_scene;
const dense_scene = core.harness.dense_scene;
const street_scene = core.harness.street_scene;
const land_scene = core.harness.land_scene;
const air_scenes = core.harness.air_scenes;
const crowd_demo = core.crowd.demo;

const usage =
    \\usage: fixtures <dir>   (writes cube.glb, checker.png, two_nodes.gltf, triangle.gltf, sky.hdr, face.glb)
    \\       fixtures --scale <project> [--static N] [--scripted N] [--asset-mb N]
    \\       fixtures --crowd <project>   (writes the 100,000-unit crowd demo as scenes/crowd.json, and the million as scenes/crowd_million.json)
    \\       fixtures --dense <project>   (writes the town and forest drawing is measured on: scenes/dense.json and scenes/dense_high.json)
    \\       fixtures --street <project> [--objects N]   (writes a street of 100,000 still objects behind walls: scenes/street.json)
    \\       fixtures --town <project> [--objects N]   (writes that street with a turning sun, forty lamps and a crowd: scenes/town.json and scenes/town_still.json)
    \\       fixtures --land <project> [--side N]   (writes an 8 km landscape with trees, rocks and bushes: scenes/land.json)
    \\       fixtures --air <project>   (writes a night street, a valley, a church and a cave made of air and sky)
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const raw = try init.minimal.args.toSlice(arena);
    if (raw.len < 2) {
        std.debug.print(usage, .{});
        return 2;
    }
    if (std.mem.eql(u8, raw[1], "--scale")) return writeScale(init, raw[2..]);
    if (std.mem.eql(u8, raw[1], "--crowd")) return writeCrowd(init, raw[2..]);
    if (std.mem.eql(u8, raw[1], "--dense")) return writeDense(init, raw[2..]);
    if (std.mem.eql(u8, raw[1], "--street")) return writeStreet(init, raw[2..], false);
    if (std.mem.eql(u8, raw[1], "--town")) return writeStreet(init, raw[2..], true);
    if (std.mem.eql(u8, raw[1], "--land")) return writeLand(init, raw[2..]);
    if (std.mem.eql(u8, raw[1], "--air")) return writeAir(init, raw[2..]);
    const dir = raw[1];
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, dir);
    for (fixtures.samples) |sample| {
        const bytes = try sample.build(arena);
        const path = try std.fs.path.join(arena, &.{ dir, sample.name });
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = bytes });
        std.debug.print("{s} ({d} bytes)\n", .{ path, bytes.len });
    }
    return 0;
}

fn writeCrowd(init: std.process.Init, args: []const [:0]const u8) !u8 {
    if (args.len != 1) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    if (!try isProject(init, root)) return 2;
    try crowd_demo.writeProject(init.io, init.gpa, root);
    std.debug.print("{s}/{s}: {d} units; open it with `zigame scenes {s} start {s}`\n", .{ root, crowd_demo.scene_path, crowd_demo.units, root, crowd_demo.scene_path });
    std.debug.print("{s}/{s}: {d} units with {d} followers each, {d} drawn\n", .{ root, crowd_demo.million_path, crowd_demo.million_units, crowd_demo.million_followers, crowd_demo.million_units * (crowd_demo.million_followers + 1) });
    return 0;
}

fn writeDense(init: std.process.Init, args: []const [:0]const u8) !u8 {
    if (args.len != 1) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    if (!try isProject(init, root)) return 2;
    const written = try dense_scene.writeProject(init.io, init.gpa, root);
    std.debug.print("{s}/{s} and {s}: {d} entities, {d} models, {d:.1} MB written\n", .{
        root,
        dense_scene.scene_path,
        dense_scene.high_scene_path,
        written.entities,
        written.models,
        @as(f64, @floatFromInt(written.bytes)) / 1_000_000.0,
    });
    return 0;
}

fn writeStreet(init: std.process.Init, args: []const [:0]const u8, town: bool) !u8 {
    var spec: street_scene.Spec = .{};
    if (args.len == 3 and std.mem.eql(u8, args[1], "--objects")) {
        spec.objects = std.fmt.parseInt(u32, args[2], 10) catch {
            std.debug.print("fixtures: --objects {s} is not a number\n", .{args[2]});
            return 2;
        };
    } else if (args.len != 1) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    if (!try isProject(init, root)) return 2;
    const bytes = if (town) try street_scene.writeTownProject(init.io, init.gpa, root, spec) else try street_scene.writeProject(init.io, init.gpa, root, spec);
    std.debug.print("{s}/{s}: {d} objects, {d:.1} MB written\n", .{ root, if (town) street_scene.town_path else street_scene.scene_path, spec.objects, @as(f64, @floatFromInt(bytes)) / 1_000_000.0 });
    return 0;
}

fn writeLand(init: std.process.Init, args: []const [:0]const u8) !u8 {
    var spec: land_scene.Spec = .{};
    if (args.len == 3 and std.mem.eql(u8, args[1], "--side")) {
        spec.side = std.fmt.parseInt(u32, args[2], 10) catch 0;
        if (spec.side < 2 or spec.side > 8193) {
            std.debug.print("fixtures: --side {s} is not a number of samples from 2 to 8193\n", .{args[2]});
            return 2;
        }
    } else if (args.len != 1) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    if (!try isProject(init, root)) return 2;
    const bytes = try land_scene.writeProject(init.io, init.gpa, root, spec);
    std.debug.print("{s}/{s}: a map of {d} x {d} samples, {d:.1} MB written\n", .{ root, land_scene.scene_path, spec.side, spec.side, @as(f64, @floatFromInt(bytes)) / 1_000_000.0 });
    return 0;
}

/// Whether `root` holds a project to write into; says so when it does not.
fn isProject(init: std.process.Init, root: []const u8) !bool {
    const manifest = try std.fs.path.join(init.arena.allocator(), &.{ root, "project.json" });
    std.Io.Dir.cwd().access(init.io, manifest, .{}) catch {
        std.debug.print("fixtures: {s} is not a zigame project (no project.json); `zigame new` it first\n", .{root});
        return false;
    };
    return true;
}

fn writeScale(init: std.process.Init, args: []const [:0]const u8) !u8 {
    if (args.len == 0) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    var spec: scale_scene.Spec = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) {
            std.debug.print("fixtures: {s} needs a value\n{s}", .{ args[index], usage });
            return 2;
        }
        const value = std.fmt.parseInt(u32, args[index + 1], 10) catch {
            std.debug.print("fixtures: {s} {s} is not a number\n", .{ args[index], args[index + 1] });
            return 2;
        };
        if (std.mem.eql(u8, args[index], "--static")) {
            spec.static = value;
        } else if (std.mem.eql(u8, args[index], "--scripted")) {
            spec.scripted = value;
        } else if (std.mem.eql(u8, args[index], "--asset-mb")) {
            spec.asset_bytes = @as(u64, value) * 1000 * 1000;
        } else {
            std.debug.print("fixtures: unknown option {s}\n{s}", .{ args[index], usage });
            return 2;
        }
    }
    if (!try isProject(init, root)) return 2;
    const written = try scale_scene.writeProject(init.io, init.gpa, root, spec);
    std.debug.print("{s}/{s}: {d} entities ({d} static, {d} scripted), {d} textures, {d:.1} MB written\n", .{
        root,
        scale_scene.scene_path,
        written.entities,
        spec.static,
        spec.scripted,
        written.textures,
        @as(f64, @floatFromInt(written.bytes)) / 1_000_000.0,
    });
    return 0;
}

fn writeAir(init: std.process.Init, args: []const [:0]const u8) !u8 {
    if (args.len != 1) {
        std.debug.print(usage, .{});
        return 2;
    }
    const root = args[0];
    if (!try isProject(init, root)) return 2;
    const bytes = try air_scenes.writeProject(init.io, init.gpa, root);
    for ([_][]const u8{ air_scenes.street_path, air_scenes.valley_path, air_scenes.church_path, air_scenes.cave_path }) |path| {
        std.debug.print("{s}/{s}\n", .{ root, path });
    }
    std.debug.print("{d:.1} MB written\n", .{@as(f64, @floatFromInt(bytes)) / 1_000_000.0});
    return 0;
}
