//! **No shader works out the way to the eye from where the camera is** but through a function that
//! knows a camera without perspective, which looks the same way everywhere: `scene_to_eye`
//! (`shaders/scene_uniforms.wgsl`), `crowd_to_eye` (`shaders/crowd_common.wgsl`), or an eye with its
//! own `.w` (`math.eyeOf`). Else an isometric game's ground gets lighter towards the picture's
//! edges, or what is drawn and what is worked out about it are turned two ways.
//!
//! It reads every shader for a line that takes the camera's place from a point, or a point from it.
//! How far along the camera's axis something is (`dot(point - scene.camera_pos, forward)`) and how
//! far off (`length(…)`) are no way to the eye.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const shader_dir = "src/shaders";

/// Lines that may, and why.
const allowed = [_]struct { []const u8, []const u8 }{
    .{ "return normalize(scene.camera_pos - at);", "`scene_to_eye` itself" },
    .{ "let to_eye = look.eye.xyz - place;", "asks for the camera's kind on the next lines" },
    .{ "return normalize(point - fall.eye.xyz);", "has asked for it on the line before" },
    .{ "select(view.eye.xyz - seen, -view.forward.xyz, flat)", "asks for it itself" },
    .{ "let to_camera_full = scene.camera_pos - position;", "how far off a particle is; it turns by `scene_to_eye`" },
    .{ "let to_camera_full = scene.camera_pos - in.center.xyz;", "how far off a sprite is; it turns by `scene_to_eye`" },
    .{ "let from_eye = place - look.eye.xyz;", "goes along the camera's own axes, right for both kinds" },
    .{ "let to_middle = middle - look.eye.xyz;", "along the camera's own axes too" },
    .{ "as_seen(0.5 * (line.left + line.right) - look.eye.xyz)", "along the camera's own axes too" },
    .{ "normalize(scene.camera_pos - env.clouds_planet.xyz)", "what is up where the camera is" },
    .{ "let away = point - scene.camera_pos;", "how far it is to the edge of the rain's map" },
    .{ "(point - fall.eye.xyz) / box", "the box of rain goes with the camera" },
    .{ "sample * frame.grid.xy - frame.eye.xy", "a landscape's squares are finer near the camera" },
    .{ "let offset = world_pos - scene.camera_pos;", "`env_from_eye` itself, how deep a point is in the air's map, and the haze seen from space" },
    .{ "let way = world_pos - scene.camera_pos;", "how soft the shadow of a cloud is far off" },
    .{ "scene.view_proj * vec4<f32>(scene.camera_pos - eye, 1.0)", "the point itself again" },
    .{ "var eye = scene.camera_pos - position;", "asks for the camera's kind on the next lines" },
    .{ "abs(dot(facing, scene.camera_pos - point))", "asks for the camera's kind on the next line" },
    .{ "let ray = there.xyz - eye;", "a camera under water" },
    .{ "(eye - height) * (2.0 * ground + eye + height)", "a height, and no camera" },
    .{ "let offset = eye - unit_center;", "a lamp's, and no camera's" },
    .{ "eye - bitcast<vec3<f32>>(trace_geometry", "where a ray of light begins, and no camera" },
};

fn isWord(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

/// Whether `word` is where a camera is: `scene.camera_pos`, `crowd.camera.xyz`, `eye`.
fn isPlace(word: []const u8) bool {
    var path = word;
    if (std.mem.lastIndexOfScalar(u8, path, '.')) |dot| {
        const lanes = path[dot + 1 ..];
        if (lanes.len > 1 and std.mem.indexOfNone(u8, lanes, "xyz") == null) path = path[0..dot];
    }
    const name = if (std.mem.lastIndexOfScalar(u8, path, '.')) |dot| path[dot + 1 ..] else path;
    for ([_][]const u8{ "camera_pos", "camera", "eye", "eye_before" }) |place| if (std.mem.eql(u8, name, place)) return true;
    return false;
}

/// Whether `line` takes the camera's place from a point or a point from it, and not only to say how far off it is.
fn turnsToCamera(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "eye.w") != null or std.mem.indexOf(u8, line, "orthographic") != null) return false;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, from, '-')) |minus| {
        from = minus + 1;
        // `a - b` and `a-b`; not `-b`, and no arrow.
        const spaced = minus > 0 and line[minus - 1] == ' ';
        if (minus == 0 or from == line.len or line[from] == '>' or spaced != (line[from] == ' ')) continue;
        const end = if (spaced) minus - 1 else minus;
        const start = if (spaced) from + 1 else from;
        var first = end;
        while (first > 0 and isWord(line[first - 1])) first -= 1;
        var last = start;
        while (last < line.len and isWord(line[last])) last += 1;
        const rest = line[last..];
        if (isPlace(line[first..end]) and !std.mem.endsWith(u8, line[0..first], "length(")) return true;
        if (!isPlace(line[start..last])) continue;
        if (std.mem.startsWith(u8, rest, ",") and std.mem.indexOf(u8, line[0..minus], "dot(") != null) continue;
        if (std.mem.endsWith(u8, line[0..first], "length(") and std.mem.startsWith(u8, rest, ")")) continue;
        return true;
    }
    return false;
}

test "what turns to the camera's place is told from what says how far off it is" {
    for ([_][]const u8{
        "let to_camera = normalize(crowd.camera.xyz - center);",
        "let to_camera = (eye - center.xyz) / max(length(eye - center.xyz), 0.0001);",
        "let view_dir = normalize(scene.camera_pos - in.world_position);",
        "if (dot(normal, view.eye.xyz - seen) < 0.0) {",
        "let way = world_pos - scene.camera_pos;",
        "let eye = normalize(scene.camera_pos-s.world);",
        "let way = world_pos-scene.camera_pos;",
    }) |line| try std.testing.expect(turnsToCamera(line));
    for ([_][]const u8{
        "let depth = dot(world_pos - scene.camera_pos, shadow_data.camera_forward.xyz);",
        "let far = length(world_pos - scene.camera_pos);",
        "high = high * length(scene.camera_pos - at);",
        "return normalize(crowd.eye.xyz - at * crowd.eye.w);",
        "let from_eye = select(place - scene.camera_pos, shadow_data.camera_forward.xyz, scene.orthographic == 1u);",
        "let own = placed.position - before.position;",
        "let up = scene.camera_pos.y - env.fog_params2.x;",
        "let depth = dot(place-scene.camera_pos,forward);",
        "let back = select(-view.forward.xyz, -eye, near);",
        "fn to_the_side(eye: vec3<f32>) -> vec3<f32> {",
    }) |line| try std.testing.expect(!turnsToCamera(line));
}

test "no shader works out the way to the eye from where the camera is, but through the function that knows one without perspective" {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, shader_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var read: usize = 0;
    var wrong: usize = 0;
    var found: [allowed.len]bool = @splat(false);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".wgsl")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 20));
        defer allocator.free(source);
        read += 1;
        var lines = std.mem.splitScalar(u8, source, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            const line = std.mem.trim(u8, if (std.mem.indexOf(u8, raw, "//")) |comment| raw[0..comment] else raw, " \t\r");
            if (!turnsToCamera(line)) continue;
            const known = for (allowed, 0..) |one, index| {
                if (std.mem.indexOf(u8, line, one[0]) != null) break index;
            } else null;
            if (known) |index| found[index] = true else {
                wrong += 1;
                std.debug.print("{s}/{s}:{d}: turns to where the camera is; ask `scene_to_eye` (this file says why): {s}\n", .{ shader_dir, entry.path, number, line });
            }
        }
    }
    for (allowed, found) |one, is_there| if (!is_there) {
        wrong += 1;
        std.debug.print("no shader has this line any more, take it off the list: {s}\n", .{one[0]});
    };
    try std.testing.expect(read > 100);
    try std.testing.expectEqual(0, wrong);
}
