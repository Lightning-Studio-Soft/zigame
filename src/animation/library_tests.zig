//! The simulation's model library (docs/RENDERING.md → "Animation" → "The
//! simulation's models").
const std = @import("std");
const library_mod = @import("library.zig");
const WalkerProject = @import("test_project.zig").WalkerProject;

const testing = std.testing;

test "the library loads a model once, remembers a failure, and reloads after invalidate" {
    var project = try WalkerProject.init();
    defer project.deinit();
    var library = library_mod.Library.init(testing.allocator);
    defer library.deinit();
    try testing.expect(library.get("assets/walker.glb") == null); // no root yet
    library.setRoot(project.root());
    const first = library.get("assets/walker.glb").?;
    try testing.expectEqual(@as(usize, 3), first.model.animations.len);
    try testing.expect(library.get("assets/walker.glb#Body").? == first);
    try testing.expect(library.get("assets/missing.glb") == null);
    try testing.expect(library.failed.contains("assets/missing.glb"));
    library.invalidate("assets/walker.glb");
    try testing.expectEqual(@as(usize, 0), library.entries.count());
    try testing.expect(library.get("assets/walker.glb") != null);
}
