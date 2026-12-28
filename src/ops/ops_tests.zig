const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const log_buffer = @import("log_buffer.zig");
const png = @import("../image/png.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const scripting = @import("../scripting/scripting.zig");
const audio = @import("../audio/audio.zig");
const particles = @import("../particles/particles.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
/// A line break inside a Lua source literal built by concatenation.
const newline = "\n";
const expectError = std.testing.expectError;
const expectEqualDeep = std.testing.expectEqualDeep;

test "creature inspection uses the live Fur maps and check only inspects declared models" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const ops = fixture.ops();
    const writer = @import("../assets/glb_writer.zig");
    const glb = try writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "Skin", .mesh = 0 }},
        .roots = &.{0},
        .meshes = &.{.{ .primitives = &.{.{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .indices = &.{ 0, 1, 2 } }} }},
    });
    defer allocator.free(glb);
    try writeProjectFile(&fixture, "assets/skin.glb", glb);
    const before = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, before);
    try expect(before.ok);
    const id = try ops.spawn(.{ .name = "Animal", .components_json =
        \\{"Transform":{},"MeshRenderer":{"mesh":"assets/skin.glb"},"Fur":{"shape_map":"assets/short.png"}}
    });
    try expectError(error.InvalidField, ops.checkCreature(allocator, .{ .entity = id }));
    const image = try png.encodeRgba(allocator, 1, 1, &.{ 128, 128, 128, 255 });
    defer allocator.free(image);
    try writeProjectFile(&fixture, "assets/short.png", image);
    const seen = try ops.checkCreature(allocator, .{ .entity = id });
    defer seen.deinit();
    try expectEqualStrings("skipped (no usable UVs)", seen.report.fur);
    try expectEqualStrings("Skin", seen.report.part);
    try expect(seen.report.failed > 0);
    try expectError(error.InvalidField, ops.checkCreature(allocator, .{ .model = "../bad.glb" }));
    try expectError(error.InvalidField, ops.checkCreature(allocator, .{ .entity = id, .out = "assets" }));
    const path = "assets/skin.glb.creature.json";
    try writeProjectFile(&fixture, path, "{\"oops\":true}");
    const bad = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, bad);
    try expect(!bad.ok);
    try writeProjectFile(&fixture, path, "{}");
    const after = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, after);
    for (after.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", path) and std.mem.indexOf(u8, diagnostic.message, "holes") != null) return;
    }
    return error.MissedOpenRim;
}

test "project metadata check reports an icon that changed after settings were saved" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const pixels: [16 * 16 * 4]u8 = @splat(255);
    const image = try png.encodeRgba(allocator, 16, 16, &pixels);
    defer allocator.free(image);
    try writeProjectFile(&fixture, "assets/icon.png", image);
    try fixture.ops().setMetadataSettings("{\"icon\":\"assets/icon.png\"}");
    try writeProjectFile(&fixture, "assets/icon.png", "broken since save");
    const report = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    try expect(!report.ok);
    var icon_error = false;
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.path) |path| {
            if (diagnostic.severity == .err and std.mem.eql(u8, path, "assets/icon.png")) icon_error = true;
        }
    }
    try expect(icon_error);
}

test "project metadata saves partial values and validates icon contents before changing the file" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const pixels: [32 * 32 * 4]u8 = @splat(255);
    const image = try png.encodeRgba(allocator, 32, 32, &pixels);
    defer allocator.free(image);
    try writeProjectFile(&fixture, "assets/icon.png", image);
    try writeProjectFile(&fixture, "assets/broken.png", "not an image");
    const rectangle = try png.encodeRgba(allocator, 16, 64, &pixels);
    defer allocator.free(rectangle);
    try writeProjectFile(&fixture, "assets/rectangle.png", rectangle);
    try fixture.session.project.setManifestKey(allocator, "future_metadata", "{\"keep\":true}");
    try fixture.ops().setMetadataSettings("{\"version\":\"1.2-rc.1\",\"author\":\"Moon Studio\"}");
    try fixture.ops().setMetadataSettings("{\"icon\":\"assets/icon.png\"}");
    const read = try fixture.ops().getMetadataSettings(allocator);
    defer allocator.free(read);
    const saved = try std.json.parseFromSlice(@import("../project/metadata_settings.zig").Settings, allocator, read, .{});
    defer saved.deinit();
    try expectEqualStrings("1.2-rc.1", saved.value.version);
    try expectEqualStrings("Moon Studio", saved.value.author);
    try expectEqualStrings("assets/icon.png", saved.value.icon);
    const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "future_metadata") != null);
    for ([_][]const u8{
        "{\"version\":\"bad/version\"}",    "{\"icon\":\"assets/missing.png\"}",
        "{\"icon\":\"assets/broken.png\"}", "{\"icon\":\"assets/rectangle.png\"}",
        "{\"icon\":\"../outside.png\"}",    "{\"publisher\":\"Typo\"}",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setMetadataSettings(bad));
    fixture.session.project.side_files = false;
    try expectError(error.IoFailed, fixture.ops().setMetadataSettings("{\"author\":null}"));
    fixture.session.project.side_files = true;
    const after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expectEqualDeep(saved.value, try fixture.session.project.manifest().metadataSettings());
    var reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try expectEqualDeep(saved.value, try reopened.project.manifest().metadataSettings());
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setMetadataSettings("{\"version\":\"2\"}");
    try fixture.ops().setPlayState(.paused);
    try fixture.ops().setMetadataSettings("{\"author\":null,\"icon\":null,\"version\":null}");
    try expectEqualDeep(@import("../project/metadata_settings.zig").Settings{}, try fixture.session.project.manifest().metadataSettings());
}

test "project metadata crosses the owner-thread mailbox" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        json: ?[]u8 = null,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            ops.setMetadataSettings("{\"version\":\"2.1\",\"author\":\"Studio\"}") catch |err| {
                self.failed = err;
                return;
            };
            self.json = ops.getMetadataSettings(std.testing.allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.json) |json| std.testing.allocator.free(json);
    try expect(worker.failed == null);
    const saved = try std.json.parseFromSlice(@import("../project/metadata_settings.zig").Settings, std.testing.allocator, worker.json.?, .{});
    defer saved.deinit();
    try expectEqualStrings("2.1", saved.value.version);
    try expectEqualStrings("Studio", fixture.session.project.manifest().author.?);
}

test "project rendering settings persist partial patches and preserve the file and live defaults on errors" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    try fixture.session.project.setManifestKey(allocator, "rendering", "{\"future_render\":7,\"post_process\":{\"future_post\":true}}");
    try fixture.ops().setRenderingSettings("{\"post_process\":{\"exposure\":1.5,\"fxaa\":true}}");
    try fixture.ops().setRenderingSettings("{\"post_process\":{\"bloom\":0.5}}");
    const saved = fixture.session.project.manifest().rendering.?.post_process.?;
    try expectEqual(@as(f32, 1.5), saved.exposure);
    try expectEqual(@as(f32, 0.5), saved.bloom);
    try expect(saved.fxaa);
    const read = try fixture.ops().getRenderingSettings(allocator);
    defer allocator.free(read);
    const normalized = try std.json.parseFromSlice(@import("../project/rendering_settings.zig").Settings, allocator, read, .{});
    defer normalized.deinit();
    try expectEqualDeep(saved, normalized.value.post_process.?);
    const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"future_render\"") != null);
    try expect(std.mem.indexOf(u8, before, "\"future_post\"") != null);
    for ([_][]const u8{
        "{\"exposure\":2}",                     "{\"post_process\":{\"typo\":1}}",              "{\"post_process\":true}",
        "{\"post_process\":{\"exposure\":33}}", "{\"post_process\":{\"color_tint\":[1,-1,1]}}",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setRenderingSettings(bad));
    fixture.session.project.side_files = false;
    try expectError(error.IoFailed, fixture.ops().setRenderingSettings("{\"post_process\":null}"));
    fixture.session.project.side_files = true;
    try expectEqualDeep(saved, fixture.session.project.manifest().rendering.?.post_process.?);
    const after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    var reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try expectEqualDeep(saved, reopened.project.manifest().rendering.?.post_process.?);
    // Rendering changes do not replace a running simulation. They can apply
    // while playing/paused and remain project defaults after Stop.
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setRenderingSettings("{\"post_process\":{\"exposure\":null}}");
    try fixture.ops().setPlayState(.paused);
    try fixture.ops().setRenderingSettings("{\"post_process\":{\"contrast\":1.5}}");
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 0), fixture.session.project.manifest().rendering.?.post_process.?.exposure);
    try expectEqual(@as(f32, 1.5), fixture.session.project.manifest().rendering.?.post_process.?.contrast);
    try fixture.ops().setRenderingSettings("{\"post_process\":null}");
    try expect(fixture.session.project.manifest().rendering.?.post_process == null);
}

test "project rendering settings answer how much memory textures may take, and a page without rows for it leaves it as saved" {
    const allocator = std.testing.allocator;
    const Settings = @import("../project/rendering_settings.zig").Settings;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    for ([_]?u32{ null, 1536 }) |saved_mb| {
        if (saved_mb != null) try fixture.ops().setRenderingSettings("{\"textures\":{\"budget_mb\":1536}}");
        const read = try fixture.ops().getRenderingSettings(allocator);
        defer allocator.free(read);
        const shown = try std.json.parseFromSlice(Settings, allocator, read, .{});
        defer shown.deinit();
        try expectEqual(saved_mb orelse 2048, shown.value.textures.?.budget_mb);
        // The editor's page: what it read, less what it has no rows for.
        const draft = try (Settings{ .post_process = .{ .exposure = 2 } }).json(allocator);
        defer allocator.free(draft);
        try fixture.ops().setRenderingSettings(draft);
        const saved = fixture.session.project.manifest().rendering.?;
        try expectEqual(@as(f32, 2), saved.post_process.?.exposure);
        try expectEqual(saved_mb, if (saved.textures) |textures| textures.budget_mb else null);
    }
}

test "project audio settings persist bus edits and change measured mixer output" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    try writeClip(&fixture, "assets/blip.wav");
    try fixture.session.project.setManifestKey(allocator, "audio", "{\"future_audio\":7}");
    try fixture.ops().setAudioSettings("{\"buses\":{\"master\":1,\"ambience\":1}}");
    try expect(fixture.session.scripts.?.audio == fixture.session.audio);
    try fixture.ops().playSound(.{ .clip = "assets/blip.wav", .bus = "ambience" });
    const full = try sessionRms(&fixture);
    try expect(full > 0.01);
    try fixture.ops().setAudioSettings("{\"buses\":{\"master\":0.5,\"ambience\":0.25,\"music\":2.5}}");
    try expect(fixture.session.scripts.?.audio == fixture.session.audio);
    try fixture.ops().playSound(.{ .clip = "assets/blip.wav", .bus = "ambience" });
    const quiet = try sessionRms(&fixture);
    try std.testing.expectApproxEqAbs(full * 0.125, quiet, full * 0.005);
    const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"future_audio\": 7") != null);
    try fixture.ops().setBusVolume(.{ .bus = "ambience", .volume = 0.75 });
    const read = try fixture.ops().getAudioSettings(allocator);
    defer allocator.free(read);
    const saved = try std.json.parseFromSlice(std.json.Value, allocator, read, .{});
    defer saved.deinit();
    try expectEqual(@as(f64, 0.25), saved.value.object.get("buses").?.object.get("ambience").?.float);
    var reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try expectEqual(@as(?f32, 0.25), reopened.audio.?.busVolume("ambience"));
    try expectEqual(@as(?f32, 2.5), reopened.audio.?.busVolume("music"));
    const retained = fixture.session.audio;
    for ([_][]const u8{
        "{\"buses\":{\"music\":-1}}",                                 "{\"buses\":{\"music\":1e100}}", "{\"bus\":{}}",
        "{\"buses\":{\"\":1}}",                                       "{\"buses\":{\"a\\u0000b\":1}}", "{\"buses\":{\"abcdefghijklmnop\":1}}",
        "{\"buses\":{\"b1\":1,\"b2\":1,\"b3\":1,\"b4\":1,\"b5\":1}}",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setAudioSettings(bad));
    try fixture.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, fixture.ops().setAudioSettings("{\"buses\":null}"));
    try fixture.ops().setPlayState(.paused);
    try expectError(error.PlayInProgress, fixture.ops().setAudioSettings("{\"buses\":null}"));
    try fixture.ops().setPlayState(.stopped);
    fixture.session.project.side_files = false;
    try expectError(error.IoFailed, fixture.ops().setAudioSettings("{\"buses\":{\"master\":0}}"));
    fixture.session.project.side_files = true;
    try expect(fixture.session.audio == retained);
    const after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try fixture.ops().setAudioSettings("{\"buses\":{\"ambience\":null,\"music\":null}}");
    try expectEqual(@as(?f32, null), fixture.session.audio.?.busVolume("ambience"));
    try expectEqual(@as(?f32, 1), fixture.session.audio.?.busVolume("music"));
    try expectEqual(@as(f32, 0.5), fixture.session.audio.?.masterVolume());
}

test "project rendering settings cross the actual owner-thread mailbox" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        json: ?[]u8 = null,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            ops.setRenderingSettings("{\"post_process\":{\"exposure\":1.5}}") catch |err| {
                self.failed = err;
                return;
            };
            self.json = ops.getRenderingSettings(std.testing.allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.json) |json| std.testing.allocator.free(json);
    try expect(worker.failed == null);
    const parsed = try std.json.parseFromSlice(@import("../project/rendering_settings.zig").Settings, std.testing.allocator, worker.json.?, .{});
    defer parsed.deinit();
    try expectEqual(@as(f32, 1.5), parsed.value.post_process.?.exposure);
    try expectEqual(@as(f32, 1.5), fixture.session.project.manifest().rendering.?.post_process.?.exposure);
}

test "project audio settings cross the owner-thread mailbox" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        json: ?[]u8 = null,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            ops.setAudioSettings("{\"buses\":{\"ambience\":0.25}}") catch |err| {
                self.failed = err;
                return;
            };
            self.json = ops.getAudioSettings(std.testing.allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.json) |json| std.testing.allocator.free(json);
    try expect(worker.failed == null);
    const parsed = try std.json.parseFromSlice(@import("../project/audio_settings.zig").Settings, std.testing.allocator, worker.json.?, .{});
    defer parsed.deinit();
    try expectEqual(@as(?f32, 0.25), parsed.value.buses.map.get("ambience"));
    try expectEqual(@as(?f32, 0.25), fixture.session.audio.?.busVolume("ambience"));
}

test "project physics settings persist together and update the stopped preview simulation" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    try fixture.session.project.setManifestKey(allocator, "future", "{\"keep\":true}");
    try fixture.session.project.setManifestKey(allocator, "collision", "{\"future_matrix\":7}");
    const physics_mod = @import("../physics/physics.zig");
    for ([_][]const u8{ "2d", "3d" }) |mode| {
        const json = try std.fmt.allocPrint(allocator, "{{\"mode\":\"{s}\",\"gravity\":[0,-3,0],\"collision\":{{\"layers\":[\"player\",\"ghost\"],\"ignore\":[[\"player\",\"ghost\"]]}}}}", .{mode});
        defer allocator.free(json);
        try fixture.ops().setPhysicsSettings(json);
        try expectEqual(physics_mod.Engine.parse(mode).?, fixture.session.physics.?.engine());
        try expect(fixture.session.scripts.?.physics == fixture.session.physics);
        const matrix = fixture.session.physics.?.layerMatrix();
        try expect(!matrix.collide(matrix.indexOf("player").?, matrix.indexOf("ghost").?));
        const ball = try fixture.ops().spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[0,10,0]},\"RigidBody\":{\"linear_damping\":0},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.5}}" });
        try fixture.ops().setPlayState(.playing);
        try fixture.ops().step(60);
        try std.testing.expectApproxEqAbs(@as(f32, -3), fixture.session.physics.?.getVelocity(ball).?[1], 0.01);
        try expectError(error.PlayInProgress, fixture.ops().setPhysicsSettings("{\"gravity\":[0,0,0]}"));
        try fixture.ops().setPlayState(.paused);
        try expectError(error.PlayInProgress, fixture.ops().setPhysicsSettings("{\"mode\":\"2d\"}"));
        try fixture.ops().setPlayState(.stopped);
        try fixture.ops().destroy(ball);
    }
    const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(before);
    const simulation = fixture.session.physics;
    for ([_][]const u8{
        "{\"mode\":\"2D\"}",                          "{\"gravity\":[0,1e100,0]}",                               "{\"gravity\":[0,-3]}",
        "{\"collision\":{\"layers\":[\"default\"]}}", "{\"collision\":{\"ignore\":[[\"player\",\"missing\"]]}}", "{\"collision\":{\"layers\":[\"player\",\"player\"]}}",
        "{\"gravty\":[0,0,0]}",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setPhysicsSettings(bad));
    try expect(fixture.session.physics == simulation);
    const after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expect(std.mem.indexOf(u8, after, "\"future_matrix\": 7") != null);
    try expect(std.mem.indexOf(u8, after, "\"future\"") != null);
    try fixture.ops().setPhysicsSettings("{\"collision\":{\"layers\":[\"default\"],\"ignore\":null},\"gravity\":null}");
    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    const saved = try reopened.manifest().physicsSettings();
    try expectEqual(@as(usize, 0), saved.collision.ignore.len);
    try expectEqual(@as(usize, 1), saved.collision.layerCount());
    try expectEqual(@import("../project/physics_settings.zig").default_gravity, saved.gravity);
    const read = try fixture.ops().getPhysicsSettings(allocator);
    defer allocator.free(read);
    const parsed = try std.json.parseFromSlice(@import("../project/physics_settings.zig").Settings, allocator, read, .{});
    defer parsed.deinit();
    try expectEqual(saved.gravity, parsed.value.gravity);
    const retained = fixture.session.physics;
    const persisted = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(persisted);
    fixture.session.project.side_files = false;
    defer fixture.session.project.side_files = true;
    try expectError(error.IoFailed, fixture.ops().setPhysicsSettings("{\"gravity\":[0,-8,0]}"));
    try expect(fixture.session.physics == retained);
    try expectEqual(saved.gravity, (try fixture.session.project.manifest().physicsSettings()).gravity);
    const refused = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(refused);
    try expectEqualStrings(persisted, refused);
}

test "project physics settings cross the owner-thread mailbox" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        json: ?[]u8 = null,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            ops.setPhysicsSettings("{\"mode\":\"2d\",\"gravity\":[0,-3,0]}") catch |err| {
                self.failed = err;
                return;
            };
            self.json = ops.getPhysicsSettings(std.testing.allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.json) |json| std.testing.allocator.free(json);
    try expect(worker.failed == null);
    const parsed = try std.json.parseFromSlice(@import("../project/physics_settings.zig").Settings, std.testing.allocator, worker.json.?, .{});
    defer parsed.deinit();
    try expectEqual(@as(f32, -3), parsed.value.gravity[1]);
    try expectEqual(@import("../physics/physics.zig").Engine.two_d, fixture.session.physics.?.engine());
}

test "window settings persist partial edits and refuse invalid values without changing the project" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    try fixture.session.project.setManifestKey(allocator, "future", "{\"keep\":true}");
    try fixture.session.project.setManifestKey(allocator, "window", "{\"width\":1920,\"future_window\":7}");
    try fixture.ops().setWindowSettings("{\"title\":\"Moon game\",\"height\":600,\"fullscreen\":true,\"vsync\":false}");
    const window = fixture.session.project.manifest().window.?;
    try expectEqualStrings("Moon game", window.title);
    try expectEqual(@as(u32, 1920), window.width);
    try expectEqual(@as(u32, 600), window.height);
    try expect(window.fullscreen and !window.vsync);
    const before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"future\"") != null);
    try expect(std.mem.indexOf(u8, before, "\"future_window\": 7") != null);
    for ([_][]const u8{
        "{\"width\":0}",                   "{\"height\":-1}",   "{\"width\":1.5}",
        "{\"width\":1e100}",               "{\"width\":65536}", "{\"vsync\":\"yes\"}",
        "{\"title\":\"bad\\u0000title\"}", "{\"widht\":800}",   "[]",
    }) |bad| try expectError(error.InvalidField, fixture.ops().setWindowSettings(bad));
    const after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try fixture.ops().setWindowSettings("{\"width\":800,\"fullscreen\":null}");
    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    try expectEqual(@as(u32, 800), reopened.manifest().window.?.width);
    try expect(!reopened.manifest().window.?.fullscreen);
    try expect(!reopened.manifest().window.?.vsync);
    const readback = try fixture.ops().getWindowSettings(allocator);
    defer allocator.free(readback);
    const parsed = try std.json.parseFromSlice(@import("../project/manifest.zig").Window, allocator, readback, .{});
    defer parsed.deinit();
    try expectEqualStrings("Moon game", parsed.value.title);
    try expectEqual(@as(u32, 800), parsed.value.width);
}

test "window settings from another thread persist through the real session mailbox" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        read: ?[]u8 = null,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            ops.setWindowSettings("{\"title\":\"Through the mailbox\",\"width\":960,\"vsync\":false}") catch |err| {
                self.failed = err;
                return;
            };
            self.read = ops.getWindowSettings(std.testing.allocator) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    defer if (worker.read) |bytes| allocator.free(bytes);
    try expect(worker.failed == null);
    const read = try std.json.parseFromSlice(@import("../project/manifest.zig").Window, allocator, worker.read.?, .{});
    defer read.deinit();
    try expectEqual(@as(u32, 960), read.value.width);
    try expectEqualStrings("Through the mailbox", read.value.title);
    var reopened = try Project.open(allocator, fixture.root);
    defer reopened.deinit();
    try expectEqualStrings(read.value.title, reopened.manifest().window.?.title);
    try expect(!reopened.manifest().window.?.vsync);
}

/// A sandbox project in a temporary directory, opened as a session with its
/// default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    const Options = struct {
        template: []const u8 = "sandbox3d",
        /// `git init` + first commit (slow, and leaves read-only objects behind).
        git: bool = false,
    };

    fn init(options: Options) !Fixture {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.fs.path.join(allocator, &.{ buf[0..len], "proj" });
        errdefer allocator.free(root);
        if (options.git) {
            try test_project.createWithGit(root, options.template, "proj");
        } else {
            var project = try Project.createWithOptions(allocator, root, options.template, "proj", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn findEntity(self: *Fixture, name: []const u8) !api.Entity {
        const list = try self.ops().listEntities(std.testing.allocator);
        defer Session.freeEntitySummaries(std.testing.allocator, list);
        for (list) |summary| {
            if (std.mem.eql(u8, summary.name, name)) return summary.id;
        }
        return error.EntityMissing;
    }
};

test "the sandbox template loads and lists its entities with component names" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const list = try fixture.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, list);
    try expect(list.len >= 5);
    const cube = try fixture.findEntity("Cube");
    for (list) |summary| {
        if (summary.id != cube) continue;
        var has_mover = false;
        var has_transform = false;
        for (summary.components) |name| {
            if (std.mem.eql(u8, name, "Mover")) has_mover = true;
            if (std.mem.eql(u8, name, "Transform")) has_transform = true;
        }
        try expect(has_mover and has_transform);
    }
}

test "spawn with components, then get_entity shows them as JSON" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const ball = try fixture.ops().spawn(.{
        .name = "Ball",
        .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"}}",
    });
    const detail = try fixture.ops().getEntity(allocator, ball);
    defer Session.freeEntityDetail(allocator, detail);
    try expectEqualStrings("Ball", detail.name);
    try expect(detail.parent == null);
    try expectEqual(@as(usize, 0), detail.children.len);
    try expect(std.mem.indexOf(u8, detail.components_json, "\"Transform\"") != null);
    try expect(std.mem.indexOf(u8, detail.components_json, "\"MeshRenderer\"") != null);
    try expect(std.mem.indexOf(u8, detail.components_json, "\"sphere\"") != null);
    const transform = fixture.session.world.getComponent(ball, Transform).?;
    try expectEqual(@as(f32, 1), transform.position[1]);
    // Omitted fields keep their defaults.
    try expectEqual(@as(f32, 1), transform.scale[0]);
}

test "spawn rejects bad input without creating an entity" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const before = fixture.session.world.entityCount();
    try expectError(error.InvalidComponent, fixture.ops().spawn(.{ .name = "X", .components_json = "{\"Rocket\":{}}" }));
    try expectError(error.InvalidJson, fixture.ops().spawn(.{ .name = "X", .components_json = "not json" }));
    try expectError(error.InvalidJson, fixture.ops().spawn(.{ .name = "X", .components_json = "[]" }));
    try expectError(error.InvalidField, fixture.ops().spawn(.{ .name = "X", .components_json = "{\"Transform\":{\"speed\":1}}" }));
    try expectError(error.InvalidField, fixture.ops().spawn(.{ .name = "X", .components_json = "{\"Transform\":{\"position\":\"here\"}}" }));
    try expectError(error.NotFound, fixture.ops().spawn(.{ .name = "X", .parent = 4242 }));
    try expectEqual(before, fixture.session.world.entityCount());
}

test "spawn with a parent links the hierarchy" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const parent = try fixture.ops().spawn(.{ .name = "Parent" });
    const child = try fixture.ops().spawn(.{ .name = "Child", .parent = parent });
    const detail = try fixture.ops().getEntity(allocator, child);
    defer Session.freeEntityDetail(allocator, detail);
    try expectEqual(parent, detail.parent.?);
    const parent_detail = try fixture.ops().getEntity(allocator, parent);
    defer Session.freeEntityDetail(allocator, parent_detail);
    try expectEqual(@as(usize, 1), parent_detail.children.len);
    try expectEqual(child, parent_detail.children[0]);
}

test "set_component is a partial update and adds a missing component" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const ball = try fixture.ops().spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    try fixture.ops().setComponent(.{ .entity = ball, .component = "Transform", .fields_json = "{\"scale\":[2,2,2]}" });
    const transform = fixture.session.world.getComponent(ball, Transform).?;
    try expectEqual(@as(f32, 3), transform.position[2]);
    try expectEqual(@as(f32, 2), transform.scale[1]);

    try fixture.ops().setComponent(.{ .entity = ball, .component = "Spinner", .fields_json = "{\"degrees_per_second\":10}" });
    const spinner = fixture.session.world.getComponent(ball, components.Spinner).?;
    try expectEqual(@as(f32, 10), spinner.degrees_per_second);
    try expect(spinner.enabled);

    try expectError(error.NotFound, fixture.ops().setComponent(.{ .entity = 999, .component = "Transform", .fields_json = "{}" }));
    try expectError(error.InvalidComponent, fixture.ops().setComponent(.{ .entity = ball, .component = "Nope", .fields_json = "{}" }));
    try expectError(error.InvalidField, fixture.ops().setComponent(.{ .entity = ball, .component = "Transform", .fields_json = "{\"position\":[1]}" }));
}

test "remove_component and destroy (recursively)" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const root = try fixture.ops().spawn(.{ .name = "Root", .components_json = "{\"Tag\":{\"value\":\"x\"}}" });
    const child = try fixture.ops().spawn(.{ .name = "Child", .parent = root });
    const grandchild = try fixture.ops().spawn(.{ .name = "Grandchild", .parent = child });

    try fixture.ops().removeComponent(root, "Tag");
    try expect(!fixture.session.world.hasComponent(root, components.Tag));
    try expectError(error.NotFound, fixture.ops().removeComponent(root, "Tag"));
    try expectError(error.InvalidComponent, fixture.ops().removeComponent(root, "Nope"));

    try fixture.ops().destroy(root);
    try expect(!fixture.session.world.isAlive(root));
    try expect(!fixture.session.world.isAlive(child));
    try expect(!fixture.session.world.isAlive(grandchild));
    try expectError(error.NotFound, fixture.ops().destroy(root));
}

test "rename changes the name every door reads, and refuses a dead entity" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const entity = try fixture.ops().spawn(.{ .name = "Before" });

    try fixture.ops().rename(entity, "After");
    try expectEqualStrings("After", fixture.session.world.getName(entity).?);

    // The other two doors read it back: `get_entity` and the scene file.
    const detail = try fixture.ops().getEntity(std.testing.allocator, entity);
    defer Session.freeEntityDetail(std.testing.allocator, detail);
    try expectEqualStrings("After", detail.name);
    try fixture.ops().saveScene("scenes/main.json");
    const written = try fixture.session.project.readFile(std.testing.allocator, "scenes/main.json", 1 << 20);
    defer std.testing.allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\"After\"") != null);
    try expect(std.mem.indexOf(u8, written, "\"Before\"") == null);

    // Longer than `world_mod.Name.max_len` is cut, not refused.
    const long: [world_mod.Name.max_len + 20]u8 = @splat('x');
    try fixture.ops().rename(entity, &long);
    try expectEqual(@as(usize, world_mod.Name.max_len), fixture.session.world.getName(entity).?.len);

    try fixture.ops().destroy(entity);
    try expectError(error.NotFound, fixture.ops().rename(entity, "Ghost"));
    try expectError(error.NotFound, fixture.ops().rename(999, "Ghost"));
}

test "play ticks the spinner, pause freezes it, stop restores the world" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const cube = try fixture.findEntity("Cube");
    const rest = fixture.session.world.getComponent(cube, Transform).?.rotation;
    try expectEqual(api.PlayState.stopped, fixture.ops().getPlayState());

    // Not playing: ticks do nothing.
    fixture.session.tick(0.5);
    try expectEqual(rest[1], fixture.session.world.getComponent(cube, Transform).?.rotation[1]);

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(0.5);
    const spun = fixture.session.world.getComponent(cube, Transform).?.rotation;
    try expect(spun[1] != rest[1]);

    try fixture.ops().setPlayState(.paused);
    fixture.session.tick(0.5);
    try expectEqual(spun[1], fixture.session.world.getComponent(cube, Transform).?.rotation[1]);

    try fixture.ops().step(3);
    try expect(fixture.session.world.getComponent(cube, Transform).?.rotation[1] != spun[1]);
    try expectEqual(api.PlayState.paused, fixture.ops().getPlayState());

    // Edits while playing are discarded by Stop.
    const extra = try fixture.ops().spawn(.{ .name = "Temporary" });
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(api.PlayState.stopped, fixture.ops().getPlayState());
    try expectEqual(rest[1], fixture.session.world.getComponent(cube, Transform).?.rotation[1]);
    try expect(!fixture.session.world.isAlive(extra) or !std.mem.eql(u8, fixture.session.world.getName(extra) orelse "", "Temporary"));
}

test "play advances Animator.time on a skinned MeshRenderer, stop restores it" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const fox = try fixture.ops().spawn(.{ .name = "Fox", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/fox.glb\"},\"Animator\":{\"clip\":\"Walk\",\"speed\":2}}" });

    // Not playing: ticks do nothing.
    fixture.session.tick(0.5);
    try expectEqual(@as(f32, 0.0), fixture.session.world.getComponent(fox, components.Animator).?.time);

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(0.5);
    try expectEqual(@as(f32, 1.0), fixture.session.world.getComponent(fox, components.Animator).?.time);

    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 0.0), fixture.session.world.getComponent(fox, components.Animator).?.time);
}

test "play advances a ParticleEmitter's burst, stop resets it" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const torch = try fixture.ops().spawn(.{ .name = "Torch", .components_json = "{\"ParticleEmitter\":{\"rate\":0,\"burst\":5,\"lifetime\":100}}" });

    // Not playing: ticks do nothing (the whole `tickSystems` step is skipped).
    fixture.session.tick(0.5);
    try expectEqual(@as(u32, 0), particles.aliveCount(&fixture.session.world, torch));

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(0.5);
    try expectEqual(@as(u32, 5), particles.aliveCount(&fixture.session.world, torch));

    // Stop restores the pre-play snapshot as a fresh World: the hidden
    // particle pool goes with it (docs/RENDERING.md → "Particles").
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(u32, 0), particles.aliveCount(&fixture.session.world, torch));
}

fn attachScript(fixture: *Fixture, entity: api.Entity, path: []const u8) !void {
    var script = components.ScriptComponent{};
    script.setPath(path);
    try fixture.session.world.setComponent(entity, components.ScriptComponent, script);
}

test "scripts run while playing, hot reload keeps their state, and stop unloads them" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try expect(fixture.session.scripts != null);
    try writeProjectFile(&fixture, "scripts/mover.lua",
        \\function on_start(self)
        \\  self.state.starts = (self.state.starts or 0) + 1
        \\end
        \\function on_update(self, dt)
        \\  local t = self:get("Transform")
        \\  self:set("Transform", { position = { x = t.position.x + dt, y = t.position.y, z = t.position.z } })
        \\end
        \\function on_reload(self)
        \\  self.state.reloaded = true
        \\end
    );
    const cube = try fixture.findEntity("Cube");
    try attachScript(&fixture, cube, "scripts/mover.lua");
    const rest = fixture.session.world.getComponent(cube, Transform).?.position;

    // Stopped: no instances, nothing moves.
    fixture.session.tick(0.5);
    try expectEqual(@as(usize, 0), fixture.session.scripts.?.instanceCount());
    try expectEqual(rest[0], fixture.session.world.getComponent(cube, Transform).?.position[0]);

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(0.5);
    try expectEqual(@as(usize, 1), fixture.session.scripts.?.instanceCount());
    try std.testing.expectApproxEqAbs(rest[0] + 0.5, fixture.session.world.getComponent(cube, Transform).?.position[0], 1e-5);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);

    // A rewrite on disk hot-reloads the running instance without a second on_start.
    try writeProjectFile(&fixture, "scripts/mover.lua",
        \\function on_start(self)
        \\  self.state.starts = (self.state.starts or 0) + 100
        \\end
        \\function on_update(self, dt)
        \\  local t = self:get("Transform")
        \\  self:set("Transform", { position = { x = t.position.x + 2 * dt, y = t.position.y, z = t.position.z } })
        \\end
        \\function on_reload(self)
        \\  self.state.reloaded = true
        \\end
    );
    syncFromDisk(&fixture);
    fixture.session.tick(0.5);
    try std.testing.expectApproxEqAbs(rest[0] + 1.5, fixture.session.world.getComponent(cube, Transform).?.position[0], 1e-5);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);

    // Stop: instances are gone and the snapshot puts the cube back.
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.session.scripts.?.instanceCount());
    try expectEqual(rest[0], fixture.session.world.getComponent(cube, Transform).?.position[0]);
}

test "a failing script is reported by check with its file and line, and stop clears it" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeProjectFile(&fixture, "scripts/broken.lua",
        \\function on_update(self, dt)
        \\  local nothing = nil
        \\  nothing.field = 1
        \\end
    );
    const cube = try fixture.findEntity("Cube");
    try attachScript(&fixture, cube, "scripts/broken.lua");

    const clean = try fixture.ops().check(std.testing.allocator);
    defer Session.freeCheckResult(std.testing.allocator, clean);
    try expect(clean.ok);

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(0.1);
    fixture.session.tick(0.1);
    // One failure, recorded once: the instance is skipped after it fails.
    try expectEqual(@as(usize, 1), fixture.session.scriptErrors().len);
    const failure = fixture.session.scriptErrors()[0];
    try expectEqual(cube, failure.entity);
    try expectEqualStrings("scripts/broken.lua", failure.path);
    try expectEqual(@as(?u32, 3), failure.line);

    const report = try fixture.ops().check(std.testing.allocator);
    defer Session.freeCheckResult(std.testing.allocator, report);
    try expect(!report.ok);
    var found = false;
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.path != null and std.mem.eql(u8, diagnostic.path.?, "scripts/broken.lua")) {
            found = true;
            try expectEqual(api.Severity.err, diagnostic.severity);
            try expectEqual(@as(?u32, 3), diagnostic.line);
            try expect(std.mem.indexOf(u8, diagnostic.message, "Cube") != null);
        }
    }
    try expect(found);

    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);
}

test "step from stopped snapshots, pauses and advances" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const cube = try fixture.findEntity("Cube");
    const rest = fixture.session.world.getComponent(cube, Transform).?.rotation;
    try fixture.ops().step(2);
    try expectEqual(api.PlayState.paused, fixture.ops().getPlayState());
    try expect(fixture.session.world.getComponent(cube, Transform).?.rotation[1] != rest[1]);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(rest[1], fixture.session.world.getComponent(cube, Transform).?.rotation[1]);
}

test "save_scene and load_scene round-trip through the project, refusing outside paths" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{ .name = "Saved", .components_json = "{\"Transform\":{\"position\":[5,6,7]}}" });
    try fixture.ops().saveScene("scenes/other.json");
    try expectEqualStrings("scenes/other.json", fixture.session.scene_path.?);

    try fixture.ops().loadScene("scenes/main.json");
    try expectError(error.EntityMissing, fixture.findEntity("Saved"));
    try fixture.ops().loadScene("scenes/other.json");
    const saved = try fixture.findEntity("Saved");
    try expectEqual(@as(f32, 7), fixture.session.world.getComponent(saved, Transform).?.position[2]);

    try expectError(error.NotFound, fixture.ops().loadScene("scenes/missing.json"));
    try expectError(error.IoFailed, fixture.ops().loadScene("../outside.json"));
    try expectError(error.IoFailed, fixture.ops().saveScene("../outside.json"));
}

test "save_scene survives being handed the session's own scene_path" {
    // ⚠ The editor's `Ctrl+S` reads the open scene's name off the session and
    // passes that very slice back in. `rememberScenePath` duped the argument
    // and then freed "the old one" — which WAS the argument — and the next line
    // logged `{s}` of it. Under the testing allocator this trips
    // `write after free` / a poisoned read; live it was a segfault inside
    // `memcpy` from `std.Io.Writer.write`, or `scene saved: UUUU…`
    // (gate run 2026-09-04, editor_stderr.log:635).
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{ .name = "Saved", .components_json = "{\"Transform\":{\"position\":[5,6,7]}}" });

    // Three in a row, exactly as the gate drive does.
    for (0..3) |_| {
        const aliased = fixture.session.scene_path.?;
        try fixture.ops().saveScene(aliased);
        // The CALLER's slice is the one that was freed: `Allocator.free`
        // `@memset`s to `undefined` under runtime safety, so before the fix
        // this reads 0xAA… — which is the `UUUU…` the status strip showed.
        try expectEqualStrings("scenes/main.json", aliased);
        try expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);
    }

    // A DIFFERENT name still replaces the stored one (the fast path must not
    // turn into "never update").
    try fixture.ops().saveScene("scenes/other.json");
    try expectEqualStrings("scenes/other.json", fixture.session.scene_path.?);
}

test "load_scene reports a broken file as InvalidJson and keeps the world" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const before = fixture.session.world.entityCount();
    const broken = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "scenes", "broken.json" });
    defer std.testing.allocator.free(broken);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = broken, .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"components\":{\"Nope\":{}}}]}" });
    try expectError(error.InvalidComponent, fixture.ops().loadScene("scenes/broken.json"));
    try expectEqual(before, fixture.session.world.entityCount());
}

test "check passes on a fresh project and reports a broken default scene" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const clean = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, clean);
    try expect(clean.ok);
    try expectEqual(@as(usize, 0), clean.diagnostics.len);

    const main_scene = try std.fs.path.join(allocator, &.{ fixture.root, "scenes", "main.json" });
    defer allocator.free(main_scene);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = main_scene, .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"components\":{\"Transform\":{\"position\":1}}}]}" });
    const broken = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, broken);
    try expect(!broken.ok);
    try expect(broken.diagnostics.len >= 1);
    try expectEqual(api.Severity.err, broken.diagnostics[0].severity);
    try expectEqualStrings("scenes/main.json", broken.diagnostics[0].path.?);
}

test "logs returns the most recent lines, newest last" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    log_buffer.clear();
    log_buffer.record(.info, .ops, "one", .{});
    log_buffer.record(.warn, .default, "two", .{});
    log_buffer.record(.err, .ops, "three", .{});
    const lines = try fixture.ops().logs(allocator, 2);
    defer Session.freeLogLines(allocator, lines);
    try expectEqual(@as(usize, 2), lines.len);
    try expectEqualStrings("warning", lines[0].level);
    try expectEqualStrings("two", lines[0].text);
    try expectEqualStrings("", lines[0].scope);
    try expectEqualStrings("error", lines[1].level);
    try expectEqualStrings("ops", lines[1].scope);
    try expectEqualStrings("three", lines[1].text);
}

test "schema for a component and for the scene" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const transform = try fixture.ops().schema(allocator, "Transform");
    defer allocator.free(transform);
    try expect(std.mem.indexOf(u8, transform, "\"position\"") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, transform, .{});
    parsed.deinit();
    const scene = try fixture.ops().schema(allocator, null);
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"entities\"") != null);
    try expect(std.mem.indexOf(u8, scene, "\"Spinner\"") != null);
    try expectError(error.InvalidComponent, fixture.ops().schema(allocator, "Nope"));
}

/// A renderer that fills the frame with one colour.
const SolidRenderer = struct {
    calls: usize = 0,
    last_camera: api.CameraChoice = .game,

    fn render(ctx: *anyopaque, allocator: std.mem.Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = world;
        _ = time;
        const self: *SolidRenderer = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_camera = camera;
        const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
        var index: usize = 0;
        while (index < pixels.len) : (index += 4) pixels[index..][0..4].* = .{ 10, 200, 30, 255 };
        return pixels;
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render };

    fn renderer(self: *SolidRenderer) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

/// A renderer that writes down the `Label` lines it was asked to draw, so a
/// test can assert what the picture SAYS without decoding a picture.
const LabelRenderer = struct {
    seen: [8][256]u8 = @splat(@splat(0)),
    lengths: [8]usize = @splat(0),
    count: usize = 0,

    fn render(ctx: *anyopaque, allocator: std.mem.Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = camera;
        _ = time;
        const self: *LabelRenderer = @ptrCast(@alignCast(ctx));
        self.count = 0;
        for (world.entitiesWith(components.Label)) |entity| {
            if (self.count == self.seen.len) break;
            const label = world.getComponent(entity, components.Label) orelse continue;
            const shown = label.getText();
            const length = @min(shown.len, self.seen[self.count].len);
            @memcpy(self.seen[self.count][0..length], shown[0..length]);
            self.lengths[self.count] = length;
            self.count += 1;
        }
        return allocator.alloc(u8, @as(usize, width) * height * 4);
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render };

    fn renderer(self: *LabelRenderer) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Whether any label the last render saw held `needle`.
    fn sawText(self: *const LabelRenderer, needle: []const u8) bool {
        for (0..self.count) |index| {
            if (std.mem.indexOf(u8, self.seen[index][0..self.lengths[index]], needle) != null) return true;
        }
        return false;
    }
};

// **A headless screenshot shows the HUD's NUMBERS, not its `{bindings}`.**
//
// `Session.tick` resolves every bound `Label` once a frame, playing or not, so
// the editor's preview reads "Pickups: 0 / 3" — but `zigame screenshot` opens a
// session, loads a scene and renders, with no tick anywhere in between. Every
// shot the agent took of a template with a HUD in it therefore said
// "Pickups: {coins} / {total}" (a person's `td2d-game.png`, 2026-09-06). The
// resolution pass now runs inside `screenshot` itself, so the CLI, the MCP tool
// and the editor's chip all get the same picture.
test "a screenshot resolves the HUD's bindings before it renders" {
    var fixture = try Fixture.init(.{ .template = "top_down_2d" });
    defer fixture.deinit();

    var labels = LabelRenderer{};
    fixture.session.setRenderer(labels.renderer());
    try fixture.ops().screenshot(.{ .path = ".zigame/screenshots/hud.png", .width = 4, .height = 3, .camera = .game });

    try expect(labels.count > 0);
    try expect(labels.sawText("Pickups: 0 / 3"));
    try expect(!labels.sawText("{coins}"));

    // **The control**: what the scene AUTHORS still has its braces, so the line
    // above is a resolution and not a template that never had a binding in it.
    var authored = false;
    for (fixture.session.world.entitiesWith(components.Label)) |entity| {
        const label = fixture.session.world.getComponent(entity, components.Label) orelse continue;
        if (std.mem.indexOf(u8, label.getTemplate(), "{coins}") != null) authored = true;
    }
    try expect(authored);
}

test "screenshot needs a renderer, then writes a PNG under the project" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    try expectError(error.NotSupported, fixture.ops().screenshot(.{ .path = "shot.png", .width = 4, .height = 3 }));

    var solid = SolidRenderer{};
    fixture.session.setRenderer(solid.renderer());
    try fixture.ops().screenshot(.{ .path = ".zigame/screenshots/shot.png", .width = 4, .height = 3, .camera = .editor });
    try expectEqual(@as(usize, 1), solid.calls);
    try expectEqual(api.CameraChoice.editor, solid.last_camera);

    const path = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame", "screenshots", "shot.png" });
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 4), image.width);
    try expectEqual(@as(u32, 3), image.height);
    try expectEqual(@as(u8, 200), image.rgba[1]);

    try expectError(error.IoFailed, fixture.ops().screenshot(.{ .path = "../escape.png", .width = 4, .height = 3 }));
    try expectError(error.InvalidField, fixture.ops().screenshot(.{ .path = "zero.png", .width = 0, .height = 3 }));

    const default_path = try fixture.session.defaultScreenshotPath(allocator);
    defer allocator.free(default_path);
    try expect(std.mem.startsWith(u8, default_path, ".zigame/screenshots/"));
    try expect(std.mem.endsWith(u8, default_path, ".png"));
}

// ─── What a screenshot, a probe and a replay may touch ──
// `screenshot` is not a mutating tool — it runs without a prompt and inside an
// Explain turn — yet it wrote a PNG to ANY absolute path (a UNC one too, which
// on Windows is an SMB connection that hands over the login hash), and over
// `project.json` or a scene. A side past the device's 8192 limit aborts the
// process inside wgpu. `replay` read any absolute path the same way.

test "a screenshot stays in the project, is a .png, and is at most 8192 pixels on a side" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    var solid = SolidRenderer{};
    fixture.session.setRenderer(solid.renderer());

    var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_len = try fixture.tmp.dir.realPath(std.testing.io, &parent_buffer);
    const outside = try std.fs.path.join(allocator, &.{ parent_buffer[0..parent_len], "outside.png" });
    defer allocator.free(outside);
    try expectError(error.IoFailed, fixture.ops().screenshot(.{ .path = outside, .width = 4, .height = 3 }));
    try expectError(error.FileNotFound, fixture.tmp.dir.access(std.testing.io, "outside.png", .{}));

    const manifest_before = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_before);
    try expectError(error.InvalidField, fixture.ops().screenshot(.{ .path = "project.json", .width = 4, .height = 3 }));
    const manifest_after = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_after);
    try expectEqualStrings(manifest_before, manifest_after);

    try expectError(error.InvalidField, fixture.ops().screenshot(.{ .path = "wide.png", .width = 8193, .height = 1 }));
    try expectError(error.InvalidField, fixture.ops().screenshot(.{ .path = "tall.png", .width = 1, .height = 100_000 }));
    try expectEqual(@as(usize, 0), solid.calls);

    // An absolute path INSIDE the project is the same file as its relative one.
    const inside = try std.fs.path.join(allocator, &.{ fixture.root, "inside.png" });
    defer allocator.free(inside);
    try fixture.ops().screenshot(.{ .path = inside, .width = 4, .height = 3 });
    try expectEqual(@as(usize, 1), solid.calls);
}

test "the command line's --out may still name any absolute path, and any name" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    var solid = SolidRenderer{};
    fixture.session.setRenderer(solid.renderer());
    var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_len = try fixture.tmp.dir.realPath(std.testing.io, &parent_buffer);
    const outside = try std.fs.path.join(allocator, &.{ parent_buffer[0..parent_len], "cli-shot" });
    defer allocator.free(outside);
    try fixture.ops().screenshot(.{ .path = outside, .allow_outside_project = true, .width = 4, .height = 3 });
    try fixture.tmp.dir.access(std.testing.io, "cli-shot", .{});
}

test "a probe rectangle as wide as a u32 is clipped, not an overflow, and the render is at most 8192" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    var solid = SolidRenderer{};
    fixture.session.setRenderer(solid.renderer());
    const measured = try fixture.ops().probePixels(.{ .x = 10, .y = 5, .width = std.math.maxInt(u32), .height = std.math.maxInt(u32), .render_width = 64, .render_height = 32 });
    try expectEqual(@as(u32, 54), measured.width);
    try expectEqual(@as(u32, 27), measured.height);
    try expectError(error.InvalidField, fixture.ops().probePixels(.{ .render_width = 8193 }));
    try expectEqual(@as(usize, 1), solid.calls);
}

test "a replay is read from inside the project only" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_len = try fixture.tmp.dir.realPath(std.testing.io, &parent_buffer);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.replay", .data = "not a recording" });
    const outside = try std.fs.path.join(allocator, &.{ parent_buffer[0..parent_len], "outside.replay" });
    defer allocator.free(outside);
    // Refused before it is read: not "not a replay this engine reads".
    try expectError(error.IoFailed, fixture.ops().replay(allocator, .{ .path = outside }));
}

// ─── Git: checkpoint and undo (real `git`; skipped when it is not installed) ─

/// Trimmed stdout of `git <args>` run in the fixture's project. Caller frees.
fn gitOutput(fixture: *Fixture, args: []const []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    var argv_buffer: [8][]const u8 = undefined;
    argv_buffer[0] = "git";
    @memcpy(argv_buffer[1 .. args.len + 1], args);
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = argv_buffer[0 .. args.len + 1], .cwd = .{ .path = fixture.root } });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (!result.term.success()) return error.GitFailed;
    const trimmed = std.mem.trim(u8, result.stdout, " \r\n");
    std.mem.copyForwards(u8, result.stdout, trimmed);
    return allocator.realloc(result.stdout, trimmed.len);
}

/// `error.SkipZigTest` unless `Project.create` made the first commit (git
/// installed, an identity configured — the same condition the project tests use).
fn requireGit(fixture: *Fixture) !void {
    const head = gitOutput(fixture, &.{ "rev-parse", "HEAD" }) catch {
        std.debug.print("git not available in this environment; skipping\n", .{});
        return error.SkipZigTest;
    };
    std.testing.allocator.free(head);
}

fn sceneFileContains(fixture: *Fixture, needle: []const u8) !bool {
    const text = try fixture.session.project.readFile(std.testing.allocator, "scenes/main.json", 1 << 20);
    defer std.testing.allocator.free(text);
    return std.mem.indexOf(u8, text, needle) != null;
}

test "checkpoint commits the working tree and reports nothing-to-commit as an empty sha" {
    var fixture = try Fixture.init(.{ .template = "empty", .git = true });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    try requireGit(&fixture);

    const clean = try fixture.ops().checkpoint(allocator, .{ .summary = "nothing" });
    defer Session.freeCheckpointResult(allocator, clean);
    try expectEqualStrings("", clean.commit);
    try expectEqual(@as(u32, 0), clean.files_changed);

    _ = try fixture.ops().spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{}}" });
    try fixture.ops().saveScene("scenes/main.json");
    const result = try fixture.ops().checkpoint(allocator, .{ .summary = "add a ball" });
    defer Session.freeCheckpointResult(allocator, result);
    try expectEqual(@as(usize, 40), result.commit.len);
    try expectEqual(@as(u32, 1), result.files_changed);

    const subject = try gitOutput(&fixture, &.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expectEqualStrings("agent: add a ball", subject);
}

test "a project without its own git repository cannot checkpoint an ancestor" {
    var parent = try Fixture.init(.{ .template = "empty", .git = true });
    defer parent.deinit();
    try requireGit(&parent);
    const allocator = std.testing.allocator;
    const before = try gitOutput(&parent, &.{ "rev-parse", "HEAD" });
    defer allocator.free(before);
    const child_path = try std.fs.path.join(allocator, &.{ parent.root, "nested" });
    defer allocator.free(child_path);
    var project = try Project.createWithOptions(allocator, child_path, "empty", "Nested", .{ .git = false });
    defer project.deinit();
    const child = try Session.open(allocator, std.testing.io, child_path);
    defer child.deinit();
    try child.loadDefaultScene();
    _ = try child.ops().spawn(.{ .name = "Uncommitted", .components_json = "{\"Transform\":{}}" });
    if (child.ops().checkpoint(allocator, .{ .summary = "must stay inside the game" })) |checkpoint| {
        Session.freeCheckpointResult(allocator, checkpoint);
        return error.InheritedParentRepository;
    } else |err| try std.testing.expectEqual(error.GitFailed, err);
    const after = try gitOutput(&parent, &.{ "rev-parse", "HEAD" });
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    const staged = try gitOutput(&parent, &.{ "diff", "--cached", "--name-only" });
    defer allocator.free(staged);
    try expectEqualStrings("", staged);
    try std.testing.expectError(error.GitFailed, project.git(&.{ "add", "-A" }));
    var history_git = @import("../history/git.zig").Runner{ .io = std.testing.io, .root = child_path };
    try std.testing.expectError(error.GitFailed, history_git.output(allocator, &.{ "rev-parse", "HEAD" }));
}

test "project git isolation preserves linked worktrees" {
    var parent = try Fixture.init(.{ .template = "empty", .git = true });
    defer parent.deinit();
    try requireGit(&parent);
    const allocator = std.testing.allocator;
    const before = try gitOutput(&parent, &.{ "rev-parse", "HEAD" });
    defer allocator.free(before);
    const linked_path = try std.fs.path.join(allocator, &.{ parent.root, "linked" });
    defer allocator.free(linked_path);
    try parent.session.project.git(&.{ "worktree", "add", "--detach", linked_path });
    const linked = try Session.open(allocator, std.testing.io, linked_path);
    defer linked.deinit();
    try linked.loadDefaultScene();
    _ = try linked.ops().spawn(.{ .name = "Linked change", .components_json = "{\"Transform\":{}}" });
    const checkpoint = try linked.ops().checkpoint(allocator, .{ .summary = "linked game only" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expectEqual(@as(usize, 40), checkpoint.commit.len);
    const after = try gitOutput(&parent, &.{ "rev-parse", "HEAD" });
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}

test "checkpoint saves the open scene first, and its own write is not reloaded" {
    var fixture = try Fixture.init(.{ .template = "empty", .git = true });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    try requireGit(&fixture);
    try expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);

    // A live edit only, no save_scene: the checkpoint must persist it.
    const unsaved = try fixture.ops().spawn(.{ .name = "Unsaved", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    try expect(!try sceneFileContains(&fixture, "\"Unsaved\""));
    const result = try fixture.ops().checkpoint(allocator, .{ .summary = "spawn while unsaved" });
    defer Session.freeCheckpointResult(allocator, result);
    try expectEqual(@as(usize, 40), result.commit.len);
    try expectEqual(@as(u32, 1), result.files_changed);
    try expect(try sceneFileContains(&fixture, "\"Unsaved\""));

    // Committed, not just written.
    const committed = try gitOutput(&fixture, &.{ "show", "HEAD:scenes/main.json" });
    defer allocator.free(committed);
    try expect(std.mem.indexOf(u8, committed, "\"Unsaved\"") != null);

    // The save went through the watcher's self-write suppression.
    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 0), fixture.session.reloads);
    try expect(fixture.session.world.isAlive(unsaved));

    // Saving an unchanged scene is still "nothing to commit".
    const again = try fixture.ops().checkpoint(allocator, .{ .summary = "nothing new" });
    defer Session.freeCheckpointResult(allocator, again);
    try expectEqualStrings("", again.commit);
}

test "undo reverts the last agent checkpoint, reloads the scene, and refuses anything else" {
    var fixture = try Fixture.init(.{ .git = true });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    try requireGit(&fixture);
    const entities_before = fixture.session.world.entityCount();

    // The engine's first commit is not an agent checkpoint.
    try expectError(error.NotAnAgentCheckpoint, fixture.session.undoLastCheckpoint(allocator));
    const head_before = try gitOutput(&fixture, &.{ "rev-parse", "HEAD" });
    defer allocator.free(head_before);

    const undone = try fixture.ops().spawn(.{ .name = "Undone", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    const checkpoint = try fixture.ops().checkpoint(allocator, .{ .summary = "add a cube to undo" });
    defer Session.freeCheckpointResult(allocator, checkpoint);
    try expect(try sceneFileContains(&fixture, "\"Undone\""));

    const undo = try fixture.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undo);
    try expectEqualStrings(checkpoint.commit, undo.reverted_sha);
    try expectEqualStrings("agent: add a cube to undo", undo.subject);
    try expectEqual(@as(u32, 1), undo.files_changed);
    try expectEqual(@as(usize, 40), undo.revert_sha.len);
    try expect(!std.mem.eql(u8, undo.revert_sha, checkpoint.commit));

    // History is linear: a new revert commit on top, the checkpoint still behind it.
    const head = try gitOutput(&fixture, &.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    try expectEqualStrings(undo.revert_sha, head);
    const parent = try gitOutput(&fixture, &.{ "rev-parse", "HEAD~1" });
    defer allocator.free(parent);
    try expectEqualStrings(checkpoint.commit, parent);
    const subject = try gitOutput(&fixture, &.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expect(std.mem.startsWith(u8, subject, "Revert \"agent: add a cube to undo\""));

    // The file and the live world are back to the checkpoint's parent.
    try expect(!try sceneFileContains(&fixture, "\"Undone\""));
    const tree = try gitOutput(&fixture, &.{ "diff", "--stat", head_before, "HEAD" });
    defer allocator.free(tree);
    try expectEqualStrings("", tree);
    try expectEqual(@as(u32, 1), fixture.session.reloads);
    try expect(!fixture.session.world.isAlive(undone) or fixture.session.world.getName(undone) == null);
    try expectError(error.EntityMissing, fixture.findEntity("Undone"));
    try expectEqual(entities_before, fixture.session.world.entityCount());

    // The revert's write was suppressed for the watcher: no second reload.
    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 1), fixture.session.reloads);

    // A revert is not an agent checkpoint either: a second undo is refused (redo
    // is the human reverting the revert), and nothing moves.
    try expectError(error.NotAnAgentCheckpoint, fixture.session.undoLastCheckpoint(allocator));
    const still = try gitOutput(&fixture, &.{ "rev-parse", "HEAD" });
    defer allocator.free(still);
    try expectEqualStrings(undo.revert_sha, still);
}

test "undo aborts a revert git cannot apply and leaves the tree as it was" {
    var fixture = try Fixture.init(.{ .template = "empty", .git = true });
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    try requireGit(&fixture);

    _ = try fixture.ops().spawn(.{ .name = "Committed", .components_json = "{\"Transform\":{}}" });
    const checkpoint = try fixture.ops().checkpoint(allocator, .{ .summary = "add committed" });
    defer Session.freeCheckpointResult(allocator, checkpoint);

    // An uncommitted edit to the same file: the revert conflicts with it.
    _ = try fixture.ops().spawn(.{ .name = "Dirty", .components_json = "{\"Transform\":{}}" });
    try fixture.ops().saveScene("scenes/main.json");
    try expectError(error.GitFailed, fixture.session.undoLastCheckpoint(allocator));

    const head = try gitOutput(&fixture, &.{ "rev-parse", "HEAD" });
    defer allocator.free(head);
    try expectEqualStrings(checkpoint.commit, head);
    try expect(try sceneFileContains(&fixture, "\"Dirty\""));
    try expect(try sceneFileContains(&fixture, "\"Committed\""));
    // No revert left in progress.
    try expect(!fixture.session.project.exists(".git/REVERT_HEAD"));
}

test "thread-safe ops run through the mailbox when the owner pumps" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const Worker = struct {
        fn run(ops: api.Ops, out: *usize, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            const list = ops.listEntities(std.testing.allocator) catch return;
            defer Session.freeEntitySummaries(std.testing.allocator, list);
            out.* = list.len;
        }
    };
    var count: usize = 0;
    var done = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ fixture.session.threadSafeOps(), &count, &done });
    while (!done.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expectEqual(fixture.session.world.entityCount(), count);
}

// ─── Hot reload (the watcher feeding the session) ───────────────────────────

/// Run two watcher scans (see → stable) and let the session apply the result.
fn syncFromDisk(fixture: *Fixture) void {
    const watcher = fixture.session.watcher.?;
    watcher.scanOnce();
    watcher.scanOnce();
    _ = fixture.session.pump();
}

fn writeProjectFile(fixture: *Fixture, rel: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, rel });
    defer std.testing.allocator.free(path);
    // A new project has no `scripts/` yet, and writeFile does not make parents.
    if (std.fs.path.dirname(path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    }
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

test "editing the open scene file on disk reloads it into the live world" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try expect(fixture.session.watcher != null);
    const cube_before = try fixture.findEntity("Cube");
    try expectEqual(@as(f32, 0.5), fixture.session.world.getComponent(cube_before, Transform).?.position[1]);

    // Move the cube by rewriting the file the way an editor or agent would.
    const original = try fixture.session.project.readFile(std.testing.allocator, "scenes/main.json", 1 << 20);
    defer std.testing.allocator.free(original);
    const moved = try std.mem.replaceOwned(u8, std.testing.allocator, original, "\"position\": [0, 0.5, 0]", "\"position\": [3, 4.5, -2]");
    defer std.testing.allocator.free(moved);
    try expect(!std.mem.eql(u8, original, moved));
    try writeProjectFile(&fixture, "scenes/main.json", moved);

    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 1), fixture.session.reloads);
    try expectEqual(@as(u32, 0), fixture.session.reload_failures);
    const cube = try fixture.findEntity("Cube");
    const position = fixture.session.world.getComponent(cube, Transform).?.position;
    try expectEqual(@as(f32, 3), position[0]);
    try expectEqual(@as(f32, 4.5), position[1]);
    try expectEqual(@as(f32, -2), position[2]);
    try expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);
}

test "a broken scene file on disk is reported and the previous world stays" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const before = fixture.session.world.entityCount();
    const cube = try fixture.findEntity("Cube");
    try writeProjectFile(&fixture, "scenes/main.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"components\": { \"Transform\": { \"position\": \"nope\" } } } ] }");
    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 0), fixture.session.reloads);
    try expectEqual(@as(u32, 1), fixture.session.reload_failures);
    try expectEqual(before, fixture.session.world.entityCount());
    try expect(fixture.session.world.isAlive(cube));
    try expectError(error.InvalidField, fixture.session.reloadScene());
}

test "save_scene's own write does not come back as a reload" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try fixture.ops().spawn(.{ .name = "Extra", .components_json = "{\"Transform\":{}}" });
    try fixture.ops().saveScene("scenes/main.json");
    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 0), fixture.session.reloads);
    try expect(fixture.session.world.isAlive(try fixture.findEntity("Extra")));
}

test "a reload while playing stops play first and loads the file" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(3);
    try expectEqual(api.PlayState.playing, fixture.ops().getPlayState());
    try expect(fixture.session.snapshot != null);
    const original = try fixture.session.project.readFile(std.testing.allocator, "scenes/main.json", 1 << 20);
    defer std.testing.allocator.free(original);
    const moved = try std.mem.replaceOwned(u8, std.testing.allocator, original, "\"position\": [0, 0.5, 0]", "\"position\": [0, 9, 0]");
    defer std.testing.allocator.free(moved);
    try writeProjectFile(&fixture, "scenes/main.json", moved);
    syncFromDisk(&fixture);
    try expectEqual(api.PlayState.stopped, fixture.ops().getPlayState());
    try expectEqual(@as(u32, 1), fixture.session.reloads);
    const cube = try fixture.findEntity("Cube");
    try expectEqual(@as(f32, 9), fixture.session.world.getComponent(cube, Transform).?.position[1]);
    try expect(fixture.session.snapshot == null);
}

test "other scene files and assets are noticed without touching the world" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const before = fixture.session.world.entityCount();
    try writeProjectFile(&fixture, "scenes/other.json", "{}");
    const asset_dir = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "assets" });
    defer std.testing.allocator.free(asset_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, asset_dir);
    try writeProjectFile(&fixture, "assets/tex.png", "png");
    syncFromDisk(&fixture);
    try expectEqual(@as(u32, 0), fixture.session.reloads);
    try expectEqual(before, fixture.session.world.entityCount());
    fixture.session.onAssetChanged("assets/tex.png", .modified);
}

// ─── Physics (docs/PHYSICS.md) ───────────────────────────────

/// Play and tick `seconds` at the session's fixed step, the way the editor and
/// `zigame run` do.
fn playFor(fixture: *Fixture, seconds: f32) !void {
    try fixture.ops().setPlayState(.playing);
    const frames: u32 = @intFromFloat(@round(seconds / Session.fixed_dt));
    var frame: u32 = 0;
    while (frame < frames) : (frame += 1) fixture.session.tick(Session.fixed_dt);
}

/// Read `self.state.<key>` from a running script instance as a number.
fn scriptStateNumber(fixture: *Fixture, instance: *scripting.Instance, key: [:0]const u8) !f64 {
    const runtime = fixture.session.scripts.?;
    const lua = runtime.lua;
    const base = lua.getTop();
    defer lua.setTop(base);
    runtime.pushRef(instance.self_ref);
    _ = lua.getField(-1, "state");
    _ = lua.getField(-1, key);
    return lua.toNumber(-1) catch error.NotANumber;
}

test "the sandbox sphere bounces on Play and rests on the ground" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try expect(fixture.session.physics != null);
    const sphere = try fixture.findEntity("Sphere");
    const radius = fixture.session.world.getComponent(sphere, components.Collider).?.radius;
    const start = fixture.session.world.getComponent(sphere, Transform).?.position[1];
    try expect(start > 2);

    // Stopped, nothing simulates: the sphere hangs where the scene put it.
    fixture.session.tick(1.0);
    try expectEqual(start, fixture.session.world.getComponent(sphere, Transform).?.position[1]);

    try fixture.ops().setPlayState(.playing);
    var bounces: u32 = 0;
    var descending = false;
    var previous = start;
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        fixture.session.tick(Session.fixed_dt);
        const height = fixture.session.world.getComponent(sphere, Transform).?.position[1];
        if (height < previous - 0.001) descending = true;
        if (descending and height > previous + 0.001) {
            bounces += 1;
            descending = false;
        }
        previous = height;
    }
    try expect(bounces >= 1);
    // At rest the centre sits exactly one radius above the ground plane.
    const resting = fixture.session.world.getComponent(sphere, Transform).?.position[1];
    try std.testing.expectApproxEqAbs(radius, resting, 1e-3);

    // Stop restores the scene, so the sphere is back where it started and the
    // bodies are gone until the next tick rebuilds them.
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(start, fixture.session.world.getComponent(sphere, Transform).?.position[1]);
    try expectEqual(@as(usize, 0), fixture.session.physics.?.bodyCount());
}

test "step advances physics while paused" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const sphere = try fixture.findEntity("Sphere");
    const start = fixture.session.world.getComponent(sphere, Transform).?.position[1];

    // `step` from stopped snapshots, pauses and ticks the same systems.
    try fixture.ops().step(30);
    try expectEqual(api.PlayState.paused, fixture.ops().getPlayState());
    const after = fixture.session.world.getComponent(sphere, Transform).?.position[1];
    try expect(after < start - 0.05);

    // Paused, a plain tick does nothing.
    fixture.session.tick(1.0);
    try expectEqual(after, fixture.session.world.getComponent(sphere, Transform).?.position[1]);
}

test "a script subscribed to collision sees the sphere land" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeProjectFile(&fixture, "scripts/watcher.lua",
        \\function on_start(self)
        \\  self.state.began = 0
        \\  self.state.normal_y = 0
        \\  zigame.on("collision", function(e)
        \\    if e.began then
        \\      self.state.began = self.state.began + 1
        \\      self.state.normal_y = e.normal.y
        \\      self.state.point_y = e.point.y
        \\    end
        \\  end)
        \\end
    );
    const cube = try fixture.findEntity("Cube");
    try attachScript(&fixture, cube, "scripts/watcher.lua");

    try playFor(&fixture, 3.0);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);

    const instance = fixture.session.scripts.?.find(cube).?;
    try expect(try scriptStateNumber(&fixture, instance, "began") >= 1);
    // The contact normal is vertical and the point is on the ground: the sphere
    // landed on the plane rather than clipping something else.
    try expect(@abs(try scriptStateNumber(&fixture, instance, "normal_y")) > 0.9);
    try std.testing.expectApproxEqAbs(
        @as(f64, 0),
        try scriptStateNumber(&fixture, instance, "point_y"),
        0.1,
    );
}

test "a script pushes a body with an impulse and reads its velocity back" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeProjectFile(&fixture, "scripts/launch.lua",
        \\function on_start(self)
        \\  self.state.pushed = false
        \\end
        \\function on_update(self, dt)
        \\  local ball = zigame.world.find("Sphere")
        \\  if not self.state.pushed then
        \\    self.state.pushed = zigame.physics.apply_impulse(ball, { x = 4, y = 0, z = 0 })
        \\  end
        \\  local v = zigame.physics.get_velocity(ball)
        \\  if v then self.state.vx = v.x end
        \\  local hit = zigame.physics.raycast({ x = 0, y = 5, z = 0 }, { x = 0, y = -1, z = 0 }, 20)
        \\  if hit then self.state.ground_y = hit.point.y end
        \\end
    );
    const cube = try fixture.findEntity("Cube");
    try attachScript(&fixture, cube, "scripts/launch.lua");

    try playFor(&fixture, 0.5);
    try expectEqual(@as(usize, 0), fixture.session.scriptErrors().len);
    const instance = fixture.session.scripts.?.find(cube).?;
    // 1 kg body, 4 N·s along x: it is moving that way now.
    try expect(try scriptStateNumber(&fixture, instance, "vx") > 3.0);
    // The downward ray found the ground plane at y = 0.
    try std.testing.expectApproxEqAbs(
        @as(f64, 0),
        try scriptStateNumber(&fixture, instance, "ground_y"),
        1e-3,
    );
}

test "set_component on a RigidBody changes the simulation on the next sync" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const sphere = try fixture.findEntity("Sphere");

    // Turn gravity off through the ops layer, exactly as an agent would.
    try fixture.ops().setComponent(.{ .entity = sphere, .component = "RigidBody", .fields_json = "{\"gravity_scale\": 0}" });
    const start = fixture.session.world.getComponent(sphere, Transform).?.position[1];
    try playFor(&fixture, 1.0);
    try std.testing.expectApproxEqAbs(
        start,
        fixture.session.world.getComponent(sphere, Transform).?.position[1],
        1e-3,
    );

    // Turn it back on mid-play: the next tick's sync re-applies it and the
    // sphere starts falling, without the body being rebuilt.
    try fixture.ops().setComponent(.{ .entity = sphere, .component = "RigidBody", .fields_json = "{\"gravity_scale\": 1}" });
    var frame: u32 = 0;
    while (frame < 60) : (frame += 1) fixture.session.tick(Session.fixed_dt);
    try expect(fixture.session.world.getComponent(sphere, Transform).?.position[1] < start - 0.5);
}

test "loading a scene rebuilds the physics bodies" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try playFor(&fixture, 0.2);
    const bodies = fixture.session.physics.?.bodyCount();
    // The ground, the sphere and the sandbox's static metal crate.
    try expectEqual(@as(usize, 3), bodies);

    // A scene load drops every body; the next tick rebuilds from the new world.
    try fixture.ops().loadScene("scenes/main.json");
    try expectEqual(@as(usize, 0), fixture.session.physics.?.bodyCount());
    try expectEqual(api.PlayState.stopped, fixture.ops().getPlayState());
    try playFor(&fixture, 0.2);
    try expectEqual(bodies, fixture.session.physics.?.bodyCount());
}

test "destroying an entity through ops removes its body" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const sphere = try fixture.findEntity("Sphere");
    try playFor(&fixture, 0.2);
    try expect(fixture.session.physics.?.hasBody(sphere));

    try fixture.ops().destroy(sphere);
    fixture.session.tick(Session.fixed_dt);
    try expect(!fixture.session.physics.?.hasBody(sphere));
}

// ─── Audio in the tick (docs/AUDIO.md) ─────────────────────────────────

/// Write a real clip into the fixture's `assets/` and return its
/// project-relative path.
fn writeClip(fixture: *Fixture, rel: []const u8) !void {
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, rel });
    defer std.testing.allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    }
    try audio.wav.writeBlip(std.testing.allocator, path, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
}

/// Loudness of the left channel of a block the session's engine mixed.
fn sessionRms(fixture: *Fixture) !f64 {
    const engine = fixture.session.audio orelse return error.NoAudio;
    const buffer = try std.testing.allocator.alloc(f32, 800 * 2);
    defer std.testing.allocator.free(buffer);
    const read = engine.readFrames(buffer);
    var sum: f64 = 0;
    var index: usize = 0;
    while (index < read * 2) : (index += 2) sum += @as(f64, buffer[index]) * @as(f64, buffer[index]);
    return @sqrt(sum / @as(f64, @floatFromInt(@max(read, 1))));
}

test "a session opens with a silent, device-free audio engine" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    // Never a device in a test build: `audio/host_mode.zig` answers `no_device` there,
    // so no test run can touch sound hardware whatever ZIGAME_AUDIO says.
    try expect(fixture.session.audio != null);
    try expectEqualStrings("<none>", fixture.session.audio.?.backendName());
    try expectEqual(@as(usize, 0), fixture.session.audio.?.soundCount());
}

test "an AudioSource in the scene plays through the tick and Stop silences it" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeClip(&fixture, "assets/blip.wav");

    const cube = try fixture.findEntity("Cube");
    try fixture.ops().setComponent(.{
        .entity = cube,
        .component = "AudioSource",
        .fields_json = "{\"clip\": \"assets/blip.wav\", \"looping\": true}",
    });

    // Sound is synced on every tick, playing or not: the editor can audition a
    // clip without pressing Play. Two sounds exist after it — this one and the
    // coin the sandbox template puts on the Sphere, which is built but never
    // started (`play_on_start` is off), so only this one is in the mix.
    fixture.session.tick(Session.fixed_dt);
    try expectEqual(@as(usize, 2), fixture.session.audio.?.soundCount());
    try expect(try sessionRms(&fixture) > 0.01);

    try playFor(&fixture, 0.1);
    try expect(try sessionRms(&fixture) > 0.01);

    // Stop restores the pre-Play scene and destroys every sound the same frame
    // — including the template's silent coin, which the next tick would build
    // again from the restored world.
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.session.audio.?.soundCount());
    try expectEqual(@as(f64, 0), try sessionRms(&fixture));
}

test "a script can play a sound in the frame it asks for it" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeClip(&fixture, "assets/blip.wav");
    try writeProjectFile(&fixture, "scripts/coin.lua", "function on_update(self, dt)" ++ newline ++
        "  if not self.state.played then" ++ newline ++
        "    zigame.audio.play('assets/blip.wav', { volume = 0.9 })" ++ newline ++
        "    self.state.played = true" ++ newline ++
        "  end" ++ newline ++
        "end" ++ newline);

    const cube = try fixture.findEntity("Cube");
    try fixture.ops().setComponent(.{
        .entity = cube,
        .component = "Script",
        .fields_json = "{\"path\": \"scripts/coin.lua\"}",
    });

    try fixture.ops().setPlayState(.playing);
    fixture.session.tick(Session.fixed_dt);
    // Audio is the last system in the tick, after scripts: the one-shot the
    // script started is already in this frame's mix.
    try expectEqual(@as(usize, 1), fixture.session.audio.?.oneShotCount());
    try expect(try sessionRms(&fixture) > 0.01);
}

test "loading a scene silences whatever the previous one was playing" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeClip(&fixture, "assets/blip.wav");
    const cube = try fixture.findEntity("Cube");
    try fixture.ops().setComponent(.{
        .entity = cube,
        .component = "AudioSource",
        .fields_json = "{\"clip\": \"assets/blip.wav\", \"looping\": true}",
    });
    // This one plus the template's own coin on the Sphere.
    fixture.session.tick(Session.fixed_dt);
    try expectEqual(@as(usize, 2), fixture.session.audio.?.soundCount());

    try fixture.ops().loadScene("scenes/main.json");
    try expectEqual(@as(usize, 0), fixture.session.audio.?.soundCount());
}

test "play_sound mixes a one-shot through the session, and every refusal has its own error" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try writeClip(&fixture, "assets/blip.wav");
    const ops = fixture.ops();

    // Nothing has been asked for yet, so the mix is exactly silent — the
    // control that proves the measurement below comes from this one-shot.
    try expectEqual(@as(f64, 0), try sessionRms(&fixture));
    try ops.playSound(.{ .clip = "assets/blip.wav", .volume = 0.9, .bus = "ui" });
    try expectEqual(@as(usize, 1), fixture.session.audio.?.oneShotCount());
    fixture.session.tick(Session.fixed_dt);
    try expect(try sessionRms(&fixture) > 0.01);

    // A spatial one-shot is a second sound, not a replacement.
    try ops.playSound(.{ .clip = "assets/blip.wav", .position = .{ 3, 0, 0 } });
    fixture.session.tick(Session.fixed_dt);
    try expectEqual(@as(usize, 2), fixture.session.audio.?.oneShotCount());

    // Every refusal is checked before the mixer is touched, so none of them
    // adds a sound.
    try expectError(error.InvalidField, ops.playSound(.{ .clip = "assets/blip.wav", .bus = "kazoo" }));
    try expectError(error.InvalidField, ops.playSound(.{ .clip = "" }));
    try expectError(error.InvalidField, ops.playSound(.{ .clip = "assets/blip.wav", .volume = -1 }));
    try expectError(error.InvalidField, ops.playSound(.{ .clip = "assets/blip.wav", .pitch = 0 }));
    try expectError(error.NotFound, ops.playSound(.{ .clip = "assets/nope.wav" }));
    try expectError(error.IoFailed, ops.playSound(.{ .clip = "../outside.wav" }));
    try expectEqual(@as(usize, 2), fixture.session.audio.?.oneShotCount());

    // A session whose engine never started answers NotSupported instead of
    // pretending it played (the machine with no sound card).
    const engine = fixture.session.audio;
    fixture.session.audio = null;
    try expectError(error.NotSupported, ops.playSound(.{ .clip = "assets/blip.wav" }));
    fixture.session.audio = engine;
}

test "AudioSource and AudioListener round-trip through a saved scene" {
    var fixture = try Fixture.init(.{ .template = "empty" });
    defer fixture.deinit();
    const speaker = try fixture.ops().spawn(.{
        .name = "Speaker",
        .components_json = "{\"AudioSource\": {\"clip\": \"assets/hum.ogg\", \"bus\": \"music\", \"load\": \"stream\", \"volume\": 0.5, \"spatial\": true, \"attenuation\": \"linear\", \"max_distance\": 40}, \"AudioListener\": {\"master_volume\": 0.75}}",
    });
    try fixture.ops().saveScene("scenes/main.json");
    try fixture.ops().loadScene("scenes/main.json");

    const source = fixture.session.world.getComponent(speaker, components.AudioSource).?;
    try expectEqualStrings("assets/hum.ogg", source.getClip());
    try expectEqualStrings("music", source.getBus());
    try expectEqual(components.LoadMode.stream, source.load);
    try expectEqual(@as(f32, 0.5), source.volume);
    try expect(source.spatial);
    try expectEqual(components.AttenuationModel.linear, source.attenuation);
    try expectEqual(@as(f32, 40), source.max_distance);
    const listener = fixture.session.world.getComponent(speaker, components.AudioListener).?;
    try expectEqual(@as(f32, 0.75), listener.master_volume);
}
