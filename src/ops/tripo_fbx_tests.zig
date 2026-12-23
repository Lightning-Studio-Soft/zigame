//! **A character Tripo sends as FBX comes in without Blender** (docs/ASSETS.md →
//! "Tripo (on the person's own account)"). In the engine tier, where the FBX reader is;
//! Tripo is the fake, so nothing is paid for.
const std = @import("std");
const fbx = @import("../assets/fbx.zig");
const fbx_fixtures = @import("../assets/fbx_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const Fixture = @import("tripo_ops_tests.zig").Fixture;

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "tripo import takes a character's FBX as it came, skeleton and clip whole" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.session.asset_host.converter = fbx.convert;
    try fixture.setKey("tsk_test_key");
    try fixture.sheet();
    fixture.tripo.model_bytes = "Kaydara FBX Binary  \x00";
    var sent = try fixture.generate(.{ .preset = "character", .sheet = "art/refs/dealer_sheet.png", .job = "dealer" });
    defer sent.deinit();
    try expectEqualStrings("", sent.refused);
    while (true) {
        var polled = try fixture.ops().tripoPoll(allocator, .{ .job = "dealer" });
        defer polled.deinit();
        if (polled.finished) break;
    }
    var download = try fixture.ops().tripoDownload(allocator, .{ .job = "dealer" });
    defer download.deinit();
    try expectEqualStrings("art/tripo/dealer/dealer.fbx", download.files[0]);
    // The credits are spent: what comes next must not ask for a program they may not have.
    if (!std.mem.startsWith(u8, download.next, "tripo_import job=dealer")) {
        std.debug.print("\nafter the download: {s}\n", .{download.next});
        return error.AsksForBlender;
    }

    // Tripo's file is binary and the fixture is text; the reader takes both.
    const pole = try fbx_fixtures.pole(allocator);
    defer allocator.free(pole);
    try fixture.write("art/tripo/dealer/dealer.fbx", pole);
    var imported = try fixture.ops().tripoImport(allocator, .{ .job = "dealer" });
    defer imported.deinit();
    try expectEqualStrings("", imported.refused);
    try expectEqualStrings("assets/models/tripo/dealer.glb", imported.files[0]);
    const path = try fixture.session.project.resolve(allocator, imported.files[0]);
    defer allocator.free(path);
    var model = try gltf.loadFile(allocator, path, null);
    defer model.deinit();
    try expectEqual(1, model.skins.len);
    try expectEqual(2, model.skins[0].joints.len);
    try expectEqual(1, model.animations.len);
}
