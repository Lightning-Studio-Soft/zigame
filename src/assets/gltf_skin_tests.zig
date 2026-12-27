//! Parser-level tests for the skinned-animation additions (skins, the node
//! hierarchy, animations, `JOINTS_0`/`WEIGHTS_0`) — docs/RENDERING.md →
//! "Animation". Two kinds of coverage:
//!  - a small **synthetic** model built here (exact byte layout under our
//!    control, so every decoded value is checked against a known-exact
//!    expectation, including error paths and weight renormalisation);
//!  - the two real Khronos sample models under `fixtures/` (end-to-end
//!    coverage against real exporter output — `animation/animator_tests.zig`
//!    exercises them numerically; this file adds a few parser-facing checks
//!    the animator tests don't).
//! `assets/fixtures.zig`'s own builders (`triangleGltf` etc.) are reused
//! unmodified to prove the skin additions are backward compatible: an
//! unskinned file still parses with empty `skins`/`animations` and a
//! populated `nodes`.
const std = @import("std");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const math = @import("../math/vec.zig");
const animator = @import("../animation/animator.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

const rigged_simple_bytes = @embedFile("fixtures/RiggedSimple.glb");
const fox_bytes = @embedFile("fixtures/Fox.glb");

fn appendFloats(list: *std.ArrayList(u8), allocator: Allocator, values: []const f32) !void {
    for (values) |value| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(value), .little);
        try list.appendSlice(allocator, &bytes);
    }
}

fn appendU8(list: *std.ArrayList(u8), allocator: Allocator, values: []const u8) !void {
    try list.appendSlice(allocator, values);
}

/// A synthetic skinned+animated triangle: two joint nodes (`JointRoot` →
/// `JointChild`, offset [0,1,0]) plus a separate `MeshNode` bound to a
/// two-joint skin, and one "Spin" animation rotating `JointChild` 90° about Z
/// over one second. `omit_weights`, when true, drops WEIGHTS_0 (the
/// JOINTS_0-without-WEIGHTS_0 error path).
fn syntheticSkinnedGltf(allocator: Allocator, omit_weights: bool) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);

    const positions_offset = bin.items.len;
    try appendFloats(&bin, allocator, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    const normals_offset = bin.items.len;
    try appendFloats(&bin, allocator, &.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 });
    const joints_offset = bin.items.len;
    // Skin-local indices: vertex 0 blends joint 0+1, vertex 1 pure joint 0,
    // vertex 2 pure joint 1.
    try appendU8(&bin, allocator, &.{ 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 });
    const weights_offset = bin.items.len;
    // Vertex 0's weights sum to 0.8, not 1 — the loader must renormalise.
    try appendFloats(&bin, allocator, &.{ 0.2, 0.2, 0.2, 0.2, 1, 0, 0, 0, 1, 0, 0, 0 });
    const ibm_offset = bin.items.len;
    // Joint 0: identity. Joint 1: translate(0, -1, 0) (row-major, translation in row 3).
    try appendFloats(&bin, allocator, &.{
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0,  0, 1,
        1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -1, 0, 1,
    });
    const times_offset = bin.items.len;
    try appendFloats(&bin, allocator, &.{ 0, 1 });
    const rotation_offset = bin.items.len;
    // t=0: identity. t=1: 90 degrees about Z ([0,0,sin45,cos45]).
    try appendFloats(&bin, allocator, &.{ 0, 0, 0, 1, 0, 0, 0.70710678, 0.70710678 });

    const uri = try fixtures.dataUri(allocator, bin.items);
    defer allocator.free(uri);

    const weights_attr = if (omit_weights) "" else ",\"WEIGHTS_0\":3";
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame gltf_skin_tests"}},
        \\"buffers":[{{"byteLength":{d},"uri":"{s}"}}],
        \\"bufferViews":[
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":36}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":36}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":12}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":48}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":128}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":8}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":32}}
        \\],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},
        \\  {{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}},
        \\  {{"bufferView":2,"componentType":5121,"count":3,"type":"VEC4"}},
        \\  {{"bufferView":3,"componentType":5126,"count":3,"type":"VEC4"}},
        \\  {{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},
        \\  {{"bufferView":5,"componentType":5126,"count":2,"type":"SCALAR"}},
        \\  {{"bufferView":6,"componentType":5126,"count":2,"type":"VEC4"}}
        \\],
        \\"meshes":[{{"name":"Tri","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"JOINTS_0":2{s}}}}}]}}],
        \\"skins":[{{"joints":[0,1],"inverseBindMatrices":4}}],
        \\"animations":[{{"name":"Spin","samplers":[{{"input":5,"output":6,"interpolation":"LINEAR"}}],"channels":[{{"sampler":0,"target":{{"node":1,"path":"rotation"}}}}]}}],
        \\"nodes":[
        \\  {{"name":"JointRoot","children":[1]}},
        \\  {{"name":"JointChild","translation":[0,1,0]}},
        \\  {{"name":"MeshNode","mesh":0,"skin":0}}
        \\],
        \\"scenes":[{{"nodes":[0,2]}}],"scene":0}}
    , .{
        bin.items.len,    uri,
        positions_offset, normals_offset,
        joints_offset,    weights_offset,
        ibm_offset,       times_offset,
        rotation_offset,  weights_attr,
    });
}

/// Parse the synthetic model. **No printing on failure**: the error path is a
/// test of its own ("JOINTS_0 without WEIGHTS_0"), and a helper that printed
/// there made a *passing* run spew "parse failed: …" — use `parseSyntheticOk`
/// when the parse is expected to succeed and the message is worth having.
fn parseSynthetic(allocator: Allocator, omit_weights: bool) !gltf.Model {
    const json = try syntheticSkinnedGltf(allocator, omit_weights);
    defer allocator.free(json);
    var diag = gltf.Diag{};
    return gltf.parse(allocator, json, null, &diag);
}

/// `parseSynthetic` for the tests that expect it to work: a failure prints the
/// loader's own diagnostic, which is the only clue a broken parse leaves.
fn parseSyntheticOk(allocator: Allocator) !gltf.Model {
    const json = try syntheticSkinnedGltf(allocator, false);
    defer allocator.free(json);
    var diag = gltf.Diag{};
    return gltf.parse(allocator, json, null, &diag) catch |err| {
        std.debug.print("parse failed: {s}\n", .{diag.message()});
        return err;
    };
}

test "synthetic: node hierarchy parents resolve, mesh node stays a root" {
    var model = try parseSyntheticOk(testing.allocator);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 3), model.nodes.len);
    try testing.expectEqual(@as(?u32, null), model.nodes[0].parent); // JointRoot
    try testing.expectEqual(@as(?u32, 0), model.nodes[1].parent); // JointChild
    try testing.expectEqual(@as(?u32, null), model.nodes[2].parent); // MeshNode
    try testing.expectEqualStrings("JointChild", model.nodes[1].name);
}

test "synthetic: skin joints and inverseBindMatrices (MAT4 accessor) decode exactly" {
    var model = try parseSyntheticOk(testing.allocator);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 1), model.skins.len);
    const skin = model.skins[0];
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, skin.joints);

    const identity = math.identity();
    for (0..4) |row| try testing.expect(@reduce(.And, skin.inverse_bind[0][row] == identity[row]));

    const translated: [4][4]f32 = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, -1, 0, 1 } };
    for (0..4) |row| {
        const got: [4]f32 = skin.inverse_bind[1][row];
        for (0..4) |col| try testing.expectApproxEqAbs(translated[row][col], got[col], 1e-6);
    }
}

test "creature inspection sees authored weights before the renderer repairs them" {
    const bytes = try syntheticSkinnedGltf(testing.allocator, false);
    defer testing.allocator.free(bytes);
    var model = try gltf.inspect(testing.allocator, bytes, null);
    defer model.deinit();
    const first = model.primitives[0].skin_vertices.?[0];
    for (first.weights) |weight| try testing.expectApproxEqAbs(@as(f32, 0.2), weight, 1e-6);
}

test "synthetic: JOINTS_0/WEIGHTS_0 use skin-local indices and renormalise" {
    var model = try parseSyntheticOk(testing.allocator);
    defer model.deinit();

    try testing.expect(model.isSkinned());
    try testing.expect(model.primitives[0].skin != null);
    const sv = model.primitives[0].skin_vertices.?;
    try testing.expectEqual(@as(usize, 3), sv.len);

    // Vertex 0: [0.2,0.2,0.2,0.2] (sum 0.8) renormalises to 0.25 each.
    try testing.expectEqual(@as(u16, 0), sv[0].joints[0]);
    try testing.expectEqual(@as(u16, 1), sv[0].joints[1]);
    inline for (0..4) |lane| try testing.expectApproxEqAbs(@as(f32, 0.25), sv[0].weights[lane], 1e-6);

    // Vertex 1: pure joint 0. Vertex 2: pure joint 1.
    try testing.expectEqual(@as(u16, 0), sv[1].joints[0]);
    try testing.expectApproxEqAbs(@as(f32, 1.0), sv[1].weights[0], 1e-6);
    try testing.expectEqual(@as(u16, 1), sv[2].joints[0]);
    try testing.expectApproxEqAbs(@as(f32, 1.0), sv[2].weights[0], 1e-6);
}

test "synthetic: animation channels/samplers parse, duration is the last keyframe" {
    var model = try parseSyntheticOk(testing.allocator);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 1), model.animations.len);
    const clip = model.findAnimation("Spin").?;
    try testing.expectEqual(@as(usize, 1), clip.channels.len);
    try testing.expectEqual(gltf.Path.rotation, clip.channels[0].path);
    try testing.expectEqual(@as(u32, 1), clip.channels[0].node);
    try testing.expectApproxEqAbs(@as(f32, 1.0), clip.duration, 1e-6);

    // Cross-check against the animator: sampling at the last keyframe returns
    // exactly the authored 90-degree-about-Z quaternion.
    const sampler = clip.samplers[clip.channels[0].sampler];
    const q = animator.sampleQuat(sampler, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 0.70710678), q[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.70710678), q[3], 1e-5);
}

test "synthetic: a skinned primitive's node transform is identity" {
    var model = try parseSyntheticOk(testing.allocator);
    defer model.deinit();

    const identity = math.identity();
    for (0..4) |row| try testing.expect(@reduce(.And, model.primitives[0].transform[row] == identity[row]));
    try testing.expectEqual(@as(u32, 2), model.primitives[0].node); // MeshNode
}

test "synthetic: JOINTS_0 without WEIGHTS_0 is a parse error" {
    const model_or_err = parseSynthetic(testing.allocator, true);
    try testing.expectError(error.InvalidDocument, model_or_err);
}

// ─── Hostile documents ──────────────────────────────────────────────────────
//
// Every index, count and offset in a glTF file is a number an attacker picks.
// The loader validates all of them at PARSE time and rejects the document with
// a `Diag` message, so `animation/animator.zig` can index `world[joint]`,
// `sampler.values[key * components]` and friends with no bound of its own.
// Each test below crashed (a safety-checked panic on an out-of-range index or
// a wrapped `@intCast`) or silently read past a buffer before that.

/// A minimal document over one data-URI buffer of `bin`, with `extra` spliced
/// in as further top-level members. Caller frees.
fn hostileGltf(allocator: Allocator, bin: []const u8, extra: []const u8) ![]u8 {
    const uri = try fixtures.dataUri(allocator, bin);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d},"uri":"{s}"}}],{s}}}
    , .{ bin.len, uri, extra });
}

/// Parse `extra` over a 64-byte buffer and require `InvalidDocument` with a
/// non-empty diagnostic. Returns the diagnostic so a test can check the wording.
fn expectRejected(extra: []const u8) !gltf.Diag {
    var bin: [64]u8 = @splat(0);
    const json = try hostileGltf(testing.allocator, &bin, extra);
    defer testing.allocator.free(json);
    var diag = gltf.Diag{};
    const result = gltf.parse(testing.allocator, json, null, &diag);
    if (result) |*model| {
        @constCast(model).deinit();
        std.debug.print("expected a rejected document, got a model: {s}\n", .{extra});
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(gltf.Error.InvalidDocument, err);
    }
    try testing.expect(diag.message().len > 0);
    return diag;
}

test "hostile: a skin joint past the node list is rejected, not indexed" {
    const diag = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"skins":[{"joints":[9999]}]
    );
    try testing.expect(std.mem.indexOf(u8, diag.message(), "9999") != null);
}

test "hostile: a joint index past u32 is rejected, not @intCast" {
    // 2^32: `@intCast(@max(0, value))` on this is a safety-checked panic in a
    // debug build and a wrapped 0 in a release one.
    _ = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"skins":[{"joints":[4294967296]}]
    );
    // Negative indices are the same class of bug from the other end.
    _ = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"skins":[{"joints":[-1]}]
    );
}

test "hostile: a skin's skeleton hint must name a real node" {
    _ = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"skins":[{"joints":[0],"skeleton":7}]
    );
}

test "hostile: an animation channel targeting a missing node is rejected" {
    _ = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":32}],
        \\"accessors":[
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR"},
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"VEC4"}
        \\],
        \\"nodes":[{"name":"Only"}],
        \\"animations":[{"samplers":[{"input":0,"output":1}],
        \\  "channels":[{"sampler":0,"target":{"node":42,"path":"rotation"}}]}]
    );
}

test "hostile: a sampler whose output does not match its keyframe count is rejected" {
    // Two input times, ONE output value: `bracket` would hand back key 1 and
    // `readVec` would read the four floats after the end of `values`.
    const diag = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":32}],
        \\"accessors":[
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR"},
        \\  {"bufferView":0,"componentType":5126,"count":1,"type":"VEC4"}
        \\],
        \\"nodes":[{"name":"Only"}],
        \\"animations":[{"samplers":[{"input":0,"output":1}],
        \\  "channels":[{"sampler":0,"target":{"node":0,"path":"rotation"}}]}]
    );
    try testing.expect(std.mem.indexOf(u8, diag.message(), "keyframe") != null);
}

test "hostile: a rotation channel on a VEC3 sampler is rejected" {
    // `sampleQuat` reads FOUR floats per key whatever the sampler says, so a
    // VEC3-typed rotation track reads one float past its last row.
    const diag = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":32}],
        \\"accessors":[
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR"},
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"VEC3"}
        \\],
        \\"nodes":[{"name":"Only"}],
        \\"animations":[{"samplers":[{"input":0,"output":1}],
        \\  "channels":[{"sampler":0,"target":{"node":0,"path":"rotation"}}]}]
    );
    try testing.expect(std.mem.indexOf(u8, diag.message(), "rotation") != null);
}

test "hostile: CUBICSPLINE without three output elements per key is rejected" {
    // The spec's 3x rule is what `cubicValue`/`cubicOutTangent` assume when
    // they index `key * components * 3 + …`.
    _ = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":64}],
        \\"accessors":[
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"SCALAR"},
        \\  {"bufferView":0,"componentType":5126,"count":2,"type":"VEC3"}
        \\],
        \\"nodes":[{"name":"Only"}],
        \\"animations":[{"samplers":[{"input":0,"output":1,"interpolation":"CUBICSPLINE"}],
        \\  "channels":[{"sampler":0,"target":{"node":0,"path":"translation"}}]}]
    );
}

test "hostile: an accessor whose span overflows or exceeds its bufferView is rejected" {
    // (count - 1) * stride wraps a usize: the span then looks small enough to
    // pass, and every later read walks off the end of the buffer.
    const overflow = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":64,"byteStride":16}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":1152921504606846976,"type":"VEC3"}],
        \\"nodes":[{"name":"Only"}],
        \\"skins":[{"joints":[0],"inverseBindMatrices":0}]
    );
    try testing.expect(overflow.message().len > 0);

    // The plain case: five VEC3s do not fit in 32 bytes.
    _ = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":32}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":5,"type":"VEC3"}],
        \\"nodes":[{"name":"Only","mesh":0}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]
    );

    // And a byteOffset past the view, which `view.data[offset..]` used to
    // slice with no check at all when `count` was 0.
    _ = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":32}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":0,"byteOffset":4096,"type":"VEC3"}],
        \\"nodes":[{"name":"Only","mesh":0}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]
    );
}

test "hostile: a bufferView whose offset plus length wraps is rejected" {
    _ = try expectRejected(
        \\"bufferViews":[{"buffer":0,"byteOffset":9223372036854775807,"byteLength":9223372036854775807}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":1,"type":"VEC3"}],
        \\"nodes":[{"name":"Only","mesh":0}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]
    );
}

test "hostile: node children, scene roots and mesh/skin references are all bounded" {
    _ = try expectRejected(
        \\"nodes":[{"name":"Only","children":[5]}]
    );
    _ = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"scenes":[{"nodes":[3]}],"scene":0
    );
    _ = try expectRejected(
        \\"nodes":[{"name":"Only"}],
        \\"scenes":[{"nodes":[0]}],"scene":9
    );
    _ = try expectRejected(
        \\"nodes":[{"name":"Only","mesh":4}]
    );
    _ = try expectRejected(
        \\"nodes":[{"name":"Only","skin":4}],
        \\"skins":[{"joints":[0]}]
    );
}

test "backward compatible: an unskinned fixture still parses with empty skins/animations" {
    const json = try fixtures.triangleGltf(testing.allocator);
    defer testing.allocator.free(json);
    var diag = gltf.Diag{};
    var model = try gltf.parse(testing.allocator, json, null, &diag);
    defer model.deinit();

    try testing.expectEqual(@as(usize, 0), model.skins.len);
    try testing.expectEqual(@as(usize, 0), model.animations.len);
    try testing.expect(!model.isSkinned());
    try testing.expectEqual(@as(usize, 1), model.nodes.len);
    try testing.expectEqualStrings("Tri", model.nodes[0].name);
    try testing.expectEqual(@as(?u32, null), model.primitives[0].skin);
    try testing.expectEqual(@as(?[]const gltf.SkinVertex, null), model.primitives[0].skin_vertices);
}

test "RiggedSimple.glb: skins/animations/nodes parse from a real exporter" {
    var diag = gltf.Diag{};
    var model = gltf.parse(testing.allocator, rigged_simple_bytes, null, &diag) catch |err| {
        std.debug.print("parse failed: {s}\n", .{diag.message()});
        return err;
    };
    defer model.deinit();

    try testing.expect(model.isSkinned());
    try testing.expectEqual(@as(usize, 5), model.nodes.len);
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqual(@as(usize, 1), model.animations.len);
}

test "Fox.glb: a heavier real file (24 joints, 3 clips) parses without error" {
    var diag = gltf.Diag{};
    var model = gltf.parse(testing.allocator, fox_bytes, null, &diag) catch |err| {
        std.debug.print("parse failed: {s}\n", .{diag.message()});
        return err;
    };
    defer model.deinit();

    try testing.expect(model.isSkinned());
    try testing.expectEqual(@as(usize, 24), model.skins[0].joints.len);
    try testing.expectEqual(@as(usize, 3), model.animations.len);
    try testing.expectEqual(@as(usize, 1728), model.primitives[0].skin_vertices.?.len);
}

/// One skinned triangle over a buffer whose JOINTS_0 names `joint` for every
/// vertex, in `component_type` (5121 bytes, 5123 shorts, 5125 ints); the
/// skin has two joints.
fn skinnedWithJoint(allocator: Allocator, joint: u32, component_type: u32) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for (0..9) |_| try bin.appendSlice(allocator, &.{ 0, 0, 0, 0 }); // positions
    const joint_size: usize = switch (component_type) {
        5121 => 1,
        5123 => 2,
        else => 4,
    };
    for (0..3) |_| {
        for (0..4) |lane| {
            var bytes: [4]u8 = @splat(0);
            std.mem.writeInt(u32, &bytes, if (lane == 0) joint else 0, .little);
            try bin.appendSlice(allocator, bytes[0..joint_size]);
        }
    }
    while (bin.items.len % 4 != 0) try bin.append(allocator, 0);
    const weights_offset = bin.items.len;
    for (0..3) |_| {
        for ([_]f32{ 1, 0, 0, 0 }) |weight| {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, @bitCast(weight), .little);
            try bin.appendSlice(allocator, &bytes);
        }
    }
    const uri = try fixtures.dataUri(allocator, bin.items);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d},"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":{d}}},{{"buffer":0,"byteOffset":{d},"byteLength":48}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":{d},"count":3,"type":"VEC4"}},{{"bufferView":2,"componentType":5126,"count":3,"type":"VEC4"}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}}}]}}],
        \\"skins":[{{"joints":[0,1]}}],
        \\"nodes":[{{"name":"Root","children":[1]}},{{"name":"Child"}},{{"mesh":0,"skin":0}}]}}
    , .{ bin.items.len, uri, weights_offset - 36, weights_offset, component_type });
}

test "hostile: a vertex naming a joint its skin does not have is rejected, not indexed" {
    // Found by the fuzz harness (docs/TESTING.md -> "Fuzzing"): the loader
    // took JOINTS_0 = 128 over a two-joint skin, and the animator and the
    // skinned pipeline index the skin's joint matrices with it.
    const past = try skinnedWithJoint(testing.allocator, 128, 5121);
    defer testing.allocator.free(past);
    var diag = gltf.Diag{};
    try testing.expectError(gltf.Error.InvalidDocument, gltf.parse(testing.allocator, past, null, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "joint 128") != null);
    // The last joint the skin has is fine.
    const last = try skinnedWithJoint(testing.allocator, 1, 5123);
    defer testing.allocator.free(last);
    var model = try gltf.parse(testing.allocator, last, null, &diag);
    model.deinit();
}

test "hostile: JOINTS_0 as 32-bit integers is rejected, not cut into a u16" {
    // glTF allows unsigned bytes and shorts only; an unsigned int of 70000 went
    // through `@intCast` into the u16 influence and panicked.
    const wide = try skinnedWithJoint(testing.allocator, 70000, 5125);
    defer testing.allocator.free(wide);
    var diag = gltf.Diag{};
    try testing.expectError(gltf.Error.InvalidDocument, gltf.parse(testing.allocator, wide, null, &diag));
}
