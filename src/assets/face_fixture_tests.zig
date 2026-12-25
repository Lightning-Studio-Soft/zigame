//! The generated head is what its tests take it for: as many shapes as asked, each
//! where `direction` says, and small beside what the shapes would take in full.
const std = @import("std");
const face_fixture = @import("face_fixture.zig");
const gltf = @import("gltf.zig");

const testing = std.testing;

test "the head has every shape under its name, each a bump of its own" {
    const count = 217;
    const bytes = try face_fixture.glb(testing.allocator, .{ .shapes = count, .band = true, .speaks = 150 });
    defer testing.allocator.free(bytes);
    var model = try gltf.parse(testing.allocator, bytes, null, null);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 2), model.primitives.len);
    const head = &model.primitives[0];
    const morph = &head.morph.?;
    try testing.expectEqual(@as(usize, count), morph.targets.len);
    var buffer: [16]u8 = undefined;
    for (morph.targets, 0..) |*target, index| {
        try testing.expectEqual(@as(?usize, index), morph.indexOf(face_fixture.nameOf(&buffer, index)));
        // Listed, and a small part of the head each (its points crowd at the top).
        try testing.expect(target.vertices != null);
        try testing.expect(target.positions.len > 0 and target.positions.len * 4 < head.mesh.vertices.len);
        const towards = face_fixture.direction(index, count);
        for (target.positions) |move| {
            const along = move[0] * towards[0] + move[1] * towards[1] + move[2] * towards[2];
            try testing.expect(along > 0 and along <= face_fixture.bump * 1.001);
        }
    }
    try testing.expectEqual(@as(usize, 2), model.animations.len);
    try testing.expectEqual(@as(usize, count + 1), model.shapes.list.len);
}
