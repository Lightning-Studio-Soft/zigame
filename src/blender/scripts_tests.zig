//! The Python the engine ships (`scripts.zig`): every script is there, named,
//! Python-shaped, and the two runners agree on the markers.
const std = @import("std");
const scripts = @import("scripts.zig");
const report = @import("report.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectPython(name: []const u8, source: []const u8) !void {
    if (source.len < 40) {
        std.debug.print("{s} is {d} bytes: not a script\n", .{ name, source.len });
        return error.NotAScript;
    }
    // No tabs (Blender's Python refuses mixed indentation) and no CR.
    if (std.mem.indexOfScalar(u8, source, '\t') != null or std.mem.indexOfScalar(u8, source, '\r') != null) {
        std.debug.print("{s} has a tab or a CR\n", .{name});
        return error.BadWhitespace;
    }
}

test "every shipped script is Python-shaped and every job script answers through zigame.result" {
    try expectPython("lib", scripts.lib);
    try expectPython("bootstrap", scripts.bootstrap);
    try expectPython("addon_init", scripts.addon_init);
    try expectPython("startup", scripts.startup);
    for (scripts.jobs) |entry| {
        try expectPython(entry.name, entry.source);
        try expect(std.mem.indexOf(u8, entry.source, "zigame.result(") != null);
    }
    for (scripts.checks) |entry| {
        try expectPython(entry.name, entry.source);
        try expect(std.mem.indexOf(u8, entry.source, "zigame.result(") != null);
        try expect(std.mem.indexOf(u8, entry.source, "\"findings\"") != null);
        try expect(std.mem.indexOf(u8, entry.source, "\"ok\"") != null);
    }
    for (scripts.stages) |entry| {
        try expectPython(entry.name, entry.source);
        try expect(std.mem.indexOf(u8, entry.source, "zigame.result(") != null);
        try expect(entry.summary.len > 0);
    }
}

test "the stages are looked up by name, in the workflow's order, and the checks by kind" {
    try expectEqualStrings("base_mesh", scripts.stages[0].name);
    try expectEqualStrings("retopo", scripts.stages[1].name);
    try expectEqualStrings("uvs", scripts.stages[2].name);
    try expectEqualStrings("materials", scripts.stages[3].name);
    try expectEqualStrings("rig", scripts.stages[4].name);
    try expectEqualStrings("poses", scripts.stages[5].name);
    try expect(scripts.stage("character") != null);
    try expect(scripts.stage("export") != null);
    try expect(scripts.stage("nope") == null);
    try expect(scripts.check("mesh") != null and scripts.check("rig") != null and scripts.check("animation") != null);
    try expect(scripts.check("colour") == null);
    try expect(scripts.job("render") != null and scripts.job("export") != null);
    var names: [512]u8 = undefined;
    const listed = scripts.stageNames(&names);
    try expect(std.mem.startsWith(u8, listed, "base_mesh, retopo, uvs"));
    try expect(std.mem.indexOf(u8, listed, "character") != null);
}

test "what the live drive on Blender 5.2.2 taught the scripts stays in them" {
    // The add-on's `register()` runs while `bpy.data` is a `_RestrictData`
    // ("'_RestrictData' object has no attribute 'filepath'"): the server
    // starts on a timer, retried, and never in `register()` itself.
    const register_at = std.mem.indexOf(u8, scripts.addon_init, "def register():").?;
    const register_body = scripts.addon_init[register_at..];
    const body_end = std.mem.indexOf(u8, register_body, "def unregister") orelse register_body.len;
    try expect(std.mem.indexOf(u8, register_body[0..body_end], "_Server()") == null);
    try expect(std.mem.indexOf(u8, register_body[0..body_end], "timers.register(_start") != null);
    // Both start-up timers are persistent: the .blend Blender was started on
    // loads right after start-up and drops every timer that is not (the
    // windowed live drive never listened when given a file).
    try expect(std.mem.indexOf(u8, scripts.addon_init, "timers.register(_start, first_interval=0.2, persistent=True)") != null);
    try expect(std.mem.indexOf(u8, scripts.startup, "timers.register(_enable, first_interval=0.5, persistent=True)") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, "except AttributeError") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, ".error") != null);
    // A save leaves no .blend1 beside a source the watcher reads.
    try expect(std.mem.indexOf(u8, scripts.lib, "save_version = 0") != null);
    // The arms join the torso through a clavicle ("3 loose parts").
    const base_mesh = scripts.stage("base_mesh").?.source;
    try expect(std.mem.indexOf(u8, base_mesh, "(\"chest\", \"clavicle.\" + side), (\"clavicle.\" + side, \"shoulder.\" + side)") != null);
    // Lone vertices go ("4 loose parts", a symmetry error of 0.03).
    try expect(std.mem.indexOf(u8, scripts.stage("retopo").?.source, "delete_loose") != null);
    // Limit, clean, normalise LAST ("1 vertices' weights do not sum to 1").
    const rig = scripts.stage("rig").?.source;
    const clean_at = std.mem.indexOf(u8, rig, "vertex_group_clean").?;
    const normalize_at = std.mem.indexOf(u8, rig, "vertex_group_normalize_all").?;
    try expect(clean_at < normalize_at);
    // The root follows the PLANTED foot, chosen by its motion ("planted
    // feet slide 0.066 m/s"; by height the rule flipped mid-cycle).
    const poses = scripts.stage("poses").?.source;
    try expect(std.mem.indexOf(u8, poses, "deltas[0].dot(forward) <= deltas[1].dot(forward)") != null);
    try expect(std.mem.indexOf(u8, poses, "offset -= slide") != null);
}

test "the runners and the engine agree on the result markers, and the add-on carries its bl_info and loopback rule" {
    try expect(std.mem.indexOf(u8, scripts.lib, "RESULT_BEGIN = \"" ++ report.result_begin ++ "\"") != null);
    try expect(std.mem.indexOf(u8, scripts.lib, "RESULT_END = \"" ++ report.result_end ++ "\"") != null);
    try expect(std.mem.indexOf(u8, scripts.bootstrap, "lib.emit_result") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, "bl_info") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, "\"127.0.0.1\"") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, "blender-session.json") != null);
    try expect(std.mem.indexOf(u8, scripts.addon_init, "bad token") != null);
    try expect(std.mem.indexOf(u8, scripts.startup, "addon_enable") != null);
    try expect(scripts.largest_script >= scripts.lib.len);
}

test "the made-to-a-bar stages ship: a creature, five props and a tree, each held to the three checks" {
    // docs/ASSETS.md -> "Made to a bar": the stages the art recipe names.
    const made = [_][]const u8{ "creature", "rock", "island", "tree", "bush", "crystal", "lantern" };
    var names: [512]u8 = undefined;
    const listed = scripts.stageNames(&names);
    for (made) |name| {
        const entry = scripts.stage(name) orelse {
            std.debug.print("no stage named {s}; the stages are {s}\n", .{ name, listed });
            return error.TestStageMissing;
        };
        try expect(std.mem.indexOf(u8, entry.source, "zigame.result(") != null);
        try expect(entry.summary.len > 0);
        try expect(std.mem.indexOf(u8, listed, name) != null);
    }
    // The workflow's order stays first: the new stages come after it.
    try expect(std.mem.startsWith(u8, listed, "base_mesh, retopo, uvs"));
    // Every prop without a rig says so, so the rig and animation checks answer
    // it green instead of "the file has no armature"; the tree sways.
    for ([_][]const u8{ "rock", "island", "bush", "crystal", "lantern", "tree" }) |name| {
        try expect(std.mem.indexOf(u8, scripts.stage(name).?.source, "lib.static_prop(") != null);
    }
    try expect(std.mem.indexOf(u8, scripts.stage("tree").?.source, "\"sway\"") != null);
    for ([_][]const u8{ "rig", "animation" }) |kind| {
        try expect(std.mem.indexOf(u8, scripts.check(kind).?.source, "lib.answer_static_prop(") != null);
    }
    // A rock is not mirrored on purpose: the mesh check measures it but does
    // not hold it to symmetry.
    try expect(std.mem.indexOf(u8, scripts.check("mesh").?.source, "zigame_symmetric") != null);
    // What building them taught the kit stays in it: the voxel lattice laid
    // off the mirror plane (a lattice line ON x = 0 folded faces into three
    // per edge), the mirror by moving vertices, the shading by the sculpted
    // surface, and a check that stops early through zigame.finish.
    try expect(std.mem.indexOf(u8, scripts.lib, "shift = Vector((float(voxel) * 0.5, 0.0, 0.0))") != null);
    try expect(std.mem.indexOf(u8, scripts.lib, "def mirror_positions(") != null);
    try expect(std.mem.indexOf(u8, scripts.lib, "def field_normals(") != null);
    try expect(std.mem.indexOf(u8, scripts.lib, "zigame.finish = finish") != null);
}
