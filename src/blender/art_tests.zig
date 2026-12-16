//! `art/` and its twins (`art.zig`): the convention, the sidecar, what a
//! target may be, and the listing.
const std = @import("std");
const art = @import("art.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "isSource, isSidecar and stem read a project-relative path" {
    try expect(art.isSource("art/hero.blend"));
    try expect(art.isSource("art/enemies/wisp.BLEND"));
    try expect(!art.isSource("assets/hero.blend"));
    try expect(!art.isSource("art/hero.blend1"));
    try expect(!art.isSource("art/notes.txt"));
    try expect(!art.isSource("artful/hero.blend"));
    try expect(art.isSidecar("art/hero.blend.export.json"));
    try expect(!art.isSidecar("art/hero.blend"));
    try expectEqualStrings("hero", art.stem("art/hero.blend"));
    try expectEqualStrings("wisp", art.stem("art/enemies/wisp.blend"));
}

test "checkTarget accepts a .glb under assets/ and refuses everything else" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("assets/models/hero.glb", try art.checkTarget(arena, "assets/models/hero.glb"));
    try expectEqualStrings("assets/x/y.glb", try art.checkTarget(arena, "assets\\x\\y.glb"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "scenes/hero.glb"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "assets/hero.gltf"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "assets/../hero.glb"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "/assets/hero.glb"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "C:\\assets\\hero.glb"));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, ""));
    try expectEqual(art.Error.BadTarget, art.checkTarget(arena, "assets//hero.glb"));
}

test "mappingFor: the convention without a sidecar, the sidecar's to and object with one, and a bad sidecar refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..length];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try art.mappingFor(arena, io, root, "art/hero.blend");
    try expectEqualStrings("assets/models/hero.glb", plain.to);
    try expect(!plain.from_sidecar);
    try expectEqualStrings("", plain.object);

    try tmp.dir.createDirPath(io, "art");
    try tmp.dir.writeFile(io, .{ .sub_path = "art/wisp.blend.export.json", .data = "{\"to\": \"assets/enemies/wisp.glb\", \"object\": \"Wisp\"}" });
    const mapped = try art.mappingFor(arena, io, root, "art/wisp.blend");
    try expectEqualStrings("assets/enemies/wisp.glb", mapped.to);
    try expectEqualStrings("Wisp", mapped.object);
    try expect(mapped.from_sidecar);

    // A sidecar with no `to` keeps the convention; one that is not JSON, or
    // names a target outside assets/, is refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "art/golem.blend.export.json", .data = "{\"object\": \"Golem\"}" });
    const partial = try art.mappingFor(arena, io, root, "art/golem.blend");
    try expectEqualStrings("assets/models/golem.glb", partial.to);
    try expectEqualStrings("Golem", partial.object);
    try tmp.dir.writeFile(io, .{ .sub_path = "art/bad.blend.export.json", .data = "{not json" });
    try expectEqual(art.Error.BadSidecar, art.mappingFor(arena, io, root, "art/bad.blend"));
    try tmp.dir.writeFile(io, .{ .sub_path = "art/out.blend.export.json", .data = "{\"to\": \"../elsewhere.glb\"}" });
    try expectEqual(art.Error.BadTarget, art.mappingFor(arena, io, root, "art/out.blend"));
}

test "listSources finds every .blend under art/, nested too, sorted, and nothing when there is no art/" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..length];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(@as(usize, 0), (try art.listSources(arena, io, root)).len);
    try tmp.dir.createDirPath(io, "art/enemies");
    try tmp.dir.writeFile(io, .{ .sub_path = "art/hero.blend", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "art/enemies/wisp.blend", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "art/hero.blend.export.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "art/notes.txt", .data = "x" });
    const sources = try art.listSources(arena, io, root);
    try expectEqual(@as(usize, 2), sources.len);
    try expectEqualStrings("art/enemies/wisp.blend", sources[0]);
    try expectEqualStrings("art/hero.blend", sources[1]);
}
