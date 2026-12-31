//! Player photos through a game script, with a real camera and GPU.
const std = @import("std");
const testing = std.testing;
const Scene = @import("measured_scene_fixture.zig").Scene;
const components = @import("../components/mod.zig");
const photos = @import("../ops/photo_ops.zig");
const png = @import("../image/png.zig");
const album = @import("../runtime/photo_album.zig");
const Session = @import("../ops/ops.zig").Session;
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const surface = @import("surface_format.zig");
const Patience = @import("../harness/patience.zig").Patience;

fn noErrors(session: *Session) !void {
    for (session.script_errors.items) |failure| std.debug.print("{s}\n", .{failure.message});
    try testing.expectEqual(0, session.script_errors.items.len);
}

test "player photo: Lua receives the PNG name and texture at window size" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    session.ui_width = 256;
    session.ui_height = 144;
    try scene.write("scripts/photo.lua",
        \\function on_start(self)
        \\  zigame.on("photo_ready", function(p)
        \\    assert(not p.file)
        \\    self.state.preview = p.texture
        \\  end)
        \\  zigame.on("photo", function(p)
        \\    assert(p.texture == self.state.preview)
        \\    assert(p.file:match("%.png$") and not p.error)
        \\    assert(p.width == 256 and p.height == 144)
        \\    self:set("MeshRenderer", {material=p.texture})
        \\    self:set_position(7, 0)
        \\  end)
        \\  assert(not zigame.photo.take({path="elsewhere.png"}))
        \\  assert(not zigame.photo.take({width=1}))
        \\  assert(not zigame.photo.take({width=0,height=1}))
        \\  assert(not zigame.photo.take({width=1.5,height=1}))
        \\  assert(not zigame.photo.take({width=4097,height=1}))
        \\  assert(not zigame.photo.take({screens="false"}))
        \\  assert(zigame.photo.take())
        \\  assert(not zigame.photo.take())
        \\  assert(zigame.photo.open_folder())
        \\  assert(not zigame.photo.open_folder())
        \\end
    );
    const ball = try scene.spawn("Ball",
        \\{"Transform":{},"MeshRenderer":{"mesh":"sphere"},"Fur":{},"Script":{"path":"scripts/photo.lua"}}
    );
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    try noErrors(session);
    try testing.expectEqual(7, session.world.getComponent(ball, components.Transform).?.position[0]);
    const texture = session.world.getComponent(ball, components.MeshRenderer).?.getMaterial();
    try testing.expectEqualStrings(album.names[0], texture);
    const image = session.photos.album.images[0].?;
    const cache = &scene.renderer.world.assets;
    cache.showPhotos(&session.photos.album);
    try testing.expectEqual(256, cache.materialTexture(texture, .color).?.width);
    try testing.expectEqual(256, scene.renderer.world.materialChoice(texture).texture.?.width);
    try testing.expectEqual(144, cache.texture(texture).?.height);
    try testing.expect(photos.request(session, .{}) != null);
    // Check the actual PNG against the image the game sees.
    var folder = try scene.tmp.dir.openDir(testing.io, "measured/.zigame/test-out/photos", .{ .iterate = true });
    defer folder.close(testing.io);
    var files = folder.iterate();
    const entry = (try files.next(testing.io)).?;
    const bytes = try folder.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    var decoded = try png.decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, image.pixels, decoded.rgba);
    try testing.expect(try files.next(testing.io) == null);
    try session.ops().setPlayState(.stopped);
    cache.showPhotos(&session.photos.album);
    try testing.expect(cache.texture(album.names[0]) == null);
    // A UHD frame fits the budget. Larger requests never reach the GPU.
    try testing.expect(photos.request(session, .{ .width = 4096, .height = 4096 }) != null);
    try testing.expect(photos.request(session, .{ .width = 3840, .height = 2160 }) == null);
    try testing.expectEqual(3840, session.photos.pending.?.width);
    try testing.expectEqual(2160, session.photos.pending.?.height);
}

test "player photo: a square frame settles the coat, keeps the post effect and draws UI and pointer only by request" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    const camera = session.findEntityByName("Camera").?;
    try session.ops().setComponent(.{ .entity = camera, .component = "Transform", .fields_json =
        \\{"position":[0,0,1.6],"rotation":[0,0,0,1]}
    });
    try session.ops().setComponent(.{ .entity = camera, .component = "PostProcess", .fields_json =
        \\{"saturation":0,"bloom":0}
    });
    _ = try scene.spawn("Coat",
        \\{"Transform":{},"MeshRenderer":{"mesh":"sphere","material":"#d24e0a"},"Fur":{"quality":"full","layers":16,"length":0.12,"root_tint":[0.08,0.02,0.01,1],"tip_tint":[1,0.48,0.1,1]}}
    );
    _ = try scene.spawn("Letters",
        \\{"Label":{"text":"PHOTO","anchor":"center","color":[1,0,0,1]}}
    );
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    const game_time = session.elapsed;
    const viewport = session.ui_width;
    const digest = session.stateDigest();
    const renderer = &scene.renderer.world;
    const before = renderer.view_frame;
    try testing.expect(photos.request(session, .{ .width = 256, .height = 256 }) == null);
    photos.finishFrame(session);
    const clean = session.photos.album.images[0].?;
    try testing.expectEqual(256, clean.width);
    try testing.expectEqual(clean.width, clean.height);
    try testing.expectEqual(before, renderer.view_frame);
    try testing.expect(!renderer.past_of_readbacks and !renderer.sampling_photo);
    try testing.expectEqual(32, renderer.fur_sample);
    try testing.expectEqual(31, renderer.past_aside.temporal.?.now.age);
    try testing.expectEqual(game_time, session.elapsed);
    try testing.expectEqual(viewport, session.ui_width);
    try testing.expectEqual(digest, session.stateDigest());
    session.photos.limits = .{};
    try testing.expect(photos.request(session, .{ .width = 256, .height = 256, .screens = true, .pointer = true }) == null);
    photos.finishFrame(session);
    const with_ui = session.photos.album.images[1].?;
    try testing.expect(!std.mem.eql(u8, clean.pixels[0..4], with_ui.pixels[0..4]));
    var letters: usize = 0;
    for (0..256 * 256) |pixel| {
        const color = clean.pixels[pixel * 4 ..][0..4];
        try testing.expect(@abs(@as(i16, color[0]) - color[1]) < 4);
        const shown = with_ui.pixels[pixel * 4 ..][0..4];
        if (shown[0] > shown[1] +| 12) letters += 1;
    }
    try testing.expect(letters > 0);
}

/// The camera close to a coat, whose hairs are too fine for one sample: each of a photo's changes it.
fn beforeCoat() !Scene {
    var scene = try Scene.init();
    errdefer scene.deinit();
    const ops = scene.session.ops();
    try ops.setComponent(.{ .entity = scene.session.findEntityByName("Camera").?, .component = "Transform", .fields_json =
        \\{"position":[0,0,1.6],"rotation":[0,0,0,1]}
    });
    _ = try scene.spawn("Coat",
        \\{"Transform":{},"MeshRenderer":{"mesh":"sphere","material":"#d24e0a"},"Fur":{"quality":"full","layers":16,"length":0.12,"root_tint":[0.08,0.02,0.01,1],"tip_tint":[1,0.48,0.1,1]}}
    );
    return scene;
}

/// What the next photo shows, freed by the caller. An error where there is none.
fn taken(session: *Session) ![]u8 {
    session.photos.limits = .{};
    const slot = session.photos.album.next;
    try testing.expectEqual(null, photos.request(session, .{ .width = 96, .height = 96, .save = false }));
    photos.finishFrame(session);
    if (session.photos.album.next == slot) return error.NoPhoto;
    return testing.allocator.dupe(u8, session.photos.album.images[slot].?.pixels);
}

test "player photo: whichever of its samples the graphics card refuses, the photo is the same" {
    defer gpu_errors.resetForTest();
    var scene = try beforeCoat();
    defer scene.deinit();
    const session = scene.session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    // The first one makes what the renderer keeps.
    testing.allocator.free(try taken(session));
    gpu_errors.refuseForTest(0, 0);
    const good = try taken(session);
    defer testing.allocator.free(good);
    const count = gpu_errors.submitsForTest();
    try testing.expect(count >= 32);
    // Of the first sample, of one in the middle, of the last one and what is read back.
    for ([_]u32{ 0, 1, count / 2, count - 2, count - 1 }) |submit| {
        errdefer std.debug.print("\nrefused: {d} of {d}\n", .{ submit, count });
        gpu_errors.refuseForTest(submit, 1);
        const again = try taken(session);
        defer testing.allocator.free(again);
        try reference_picture.expectSame(good, again);
        // It didn't go on with the samples after that one.
        const drawn = gpu_errors.submitsForTest();
        errdefer std.debug.print("\n{d} submits\n", .{drawn});
        try testing.expect(drawn > count and drawn <= count + submit + 2 * (count / 32 + 1));
        try testing.expect(!scene.renderer.world.past_of_readbacks and !scene.renderer.world.sampling_photo);
    }
}

test "player photo: one that the graphics card refuses twice is none, the game is told, and the next one is right" {
    defer gpu_errors.resetForTest();
    var scene = try beforeCoat();
    defer scene.deinit();
    const session = scene.session;
    try scene.write("scripts/refused.lua",
        \\function on_start(self)
        \\  zigame.on("photo_ready", function() error("there is no picture") end)
        \\  zigame.on("photo", function(p)
        \\    assert(not p.file and not p.texture and p.error:find("graphics card refused"), p.error)
        \\    self:set_position(3, 0)
        \\  end)
        \\  assert(zigame.photo.take({width=96, height=96}))
        \\end
    );
    const actor = try scene.spawn("Photographer",
        \\{"Transform":{},"Script":{"path":"scripts/refused.lua"}}
    );
    gpu_errors.refuseForTest(0, std.math.maxInt(u32));
    try session.ops().step(2);
    try noErrors(session);
    try testing.expectEqual(3, session.world.getComponent(actor, components.Transform).?.position[0]);
    try testing.expect(session.photos.album.images[0] == null);
    try testing.expectError(error.FileNotFound, scene.tmp.dir.access(testing.io, "measured/.zigame/test-out/photos", .{}));
    // The script has nothing to say of the next ones.
    session.world.destroyEntity(actor);
    gpu_errors.refuseForTest(0, 0);
    const next = try taken(session);
    defer testing.allocator.free(next);
    const after = try taken(session);
    defer testing.allocator.free(after);
    try reference_picture.expectSame(after, next);
}

test "player photo: a missing renderer and a blocked folder both reach the listener" {
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.write("scripts/missing.lua",
        \\function on_start(self)
        \\  zigame.on("photo", function(p)
        \\    assert(not p.file and not p.texture and #p.error > 0)
        \\    self:set_position(self.state.count + 1,0)
        \\    self.state.count = self.state.count + 1
        \\  end)
        \\  self.state.count = 0
        \\  assert(zigame.photo.take({width=64,height=64}))
        \\end
    );
    const actor = try scene.spawn("Photographer",
        \\{"Transform":{},"Script":{"path":"scripts/missing.lua"}}
    );
    const session = scene.session;
    session.setRenderer(null);
    try session.ops().step(2);
    try noErrors(session);
    try testing.expectEqual(1, session.world.getComponent(actor, components.Transform).?.position[0]);
    session.setRenderer(scene.renderer.renderer());
    try scene.write(".zigame/test-out/photos", "occupied");
    try session.ops().step(60);
    try testing.expect(photos.request(session, .{ .width = 64, .height = 64 }) == null);
    try session.ops().step(2);
    try noErrors(session);
    try testing.expectEqual(2, session.world.getComponent(actor, components.Transform).?.position[0]);
    // The disk failed. The player still has the preview.
    try testing.expect(session.photos.album.images[0] != null);
}

test "player photo: where no photo can be taken every accepted request still gets its answer" {
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.write("scripts/browser.lua",
        \\function on_start(self)
        \\  zigame.on("photo_ready", function() error("there is no picture") end)
        \\  zigame.on("photo", function(p)
        \\    assert(not p.file and not p.texture and #p.error > 0)
        \\    self.state.count = self.state.count + 1
        \\    self:set_position(self.state.count,0)
        \\  end)
        \\  self.state.count = 0
        \\  assert(zigame.photo.take({width=64,height=64}))
        \\end
    );
    const actor = try scene.spawn("Photographer",
        \\{"Transform":{},"Script":{"path":"scripts/browser.lua"}}
    );
    const session = scene.session;
    session.photos.works = false;
    try session.ops().step(2);
    try noErrors(session);
    try testing.expectEqual(1, session.world.getComponent(actor, components.Transform).?.position[0]);
    try testing.expect(photos.request(session, .{ .width = 64, .height = 64, .save = false }) == null);
    try session.ops().step(3);
    try noErrors(session);
    try testing.expectEqual(2, session.world.getComponent(actor, components.Transform).?.position[0]);
}

test "player photo: a game window writes off the tick, opens only its folder and never does either on replay" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    const plan = surface.choose(&.{surface.rgba8_unorm}, &surface.world_direct);
    const device = scene.device;
    var graphics = @import("../runtime/standalone.zig").Graphics.init(testing.allocator, device.device, device.queue, plan, scene.root, &session.world, .{});
    defer graphics.deinit();
    const Recorder = struct {
        var root: []const u8 = "";
        var opens: std.atomic.Value(usize) = .init(0);
        var correct: bool = false;

        fn pictures() ?[]const u8 {
            return root;
        }
        fn reveal(_: std.Io, path: []const u8) bool {
            correct = std.mem.eql(u8, std.fs.path.basename(path), "Measured") and
                std.mem.eql(u8, std.fs.path.dirname(path).?, root);
            _ = opens.fetchAdd(1, .release);
            return correct;
        }
    };
    Recorder.root = scene.root;
    Recorder.opens.store(0, .release);
    defer Recorder.root = "";
    session.interactive_play = true;
    session.photos.desktop = .{ .pictures = Recorder.pictures, .reveal = Recorder.reveal };
    session.photos.camera = graphics.photoCamera(device.instance);
    try session.ops().setPlayState(.playing);
    try testing.expect(photos.request(session, null) == null);
    try testing.expect(photos.request(session, null) != null);
    var opening: Patience = .start(testing.io, "the game folder to open");
    while (Recorder.opens.load(.acquire) == 0) {
        _ = opening.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(1, Recorder.opens.load(.acquire));
    try testing.expect(Recorder.correct);
    try testing.expect(photos.request(session, .{ .width = 128, .height = 96 }) == null);
    photos.finishFrame(session);
    try testing.expect(session.photos.worker != null);
    try testing.expect(photos.request(session, .{}) != null);
    var saving: Patience = .start(testing.io, "the photo to be saved");
    while (session.photos.worker != null) {
        _ = saving.due();
        photos.finishFrame(session);
        if (session.photos.worker == null) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(session.photos.album.images[0] != null);
    try expectOnePhoto(&scene, "measured/Measured");
    session.players.watched = true;
    session.photos.limits = .{};
    try testing.expectEqual(null, photos.request(session, null));
    try testing.expect(photos.request(session, .{ .width = 96, .height = 96 }) == null);
    photos.finishFrame(session);
    try testing.expect(session.photos.worker == null);
    try expectOnePhoto(&scene, "measured/.zigame/test-out/photos");
    try expectOnePhoto(&scene, "measured/Measured");
    try testing.expectEqual(1, Recorder.opens.load(.acquire));
    // A scene switch cannot leak a completion to the next listener.
    session.players.watched = false;
    session.photos.limits = .{};
    try testing.expect(photos.request(session, .{ .width = 128, .height = 96 }) == null);
    photos.finishFrame(session);
    session.photos.reset();
    try testing.expect(session.photos.worker != null);
    try testing.expect(session.photos.album.images[0] == null);
    try testing.expect(session.photos.album.images[1] == null);
}

fn expectOnePhoto(scene: *Scene, path: []const u8) !void {
    var folder = try scene.tmp.dir.openDir(testing.io, path, .{ .iterate = true });
    defer folder.close(testing.io);
    var files = folder.iterate();
    const file = (try files.next(testing.io)) orelse return error.PhotoMissing;
    try testing.expect(std.mem.endsWith(u8, file.name, ".png"));
    try testing.expect(try files.next(testing.io) == null);
}

test "player photo: one that is only shown writes no file, and two of them need no pause" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    try scene.write("scripts/pair.lua",
        \\function on_start(self)
        \\  zigame.on("photo", function() error("nothing was saved") end)
        \\  zigame.on("photo_ready", function(p)
        \\    local x = self:get("Transform").position.x + 1
        \\    assert(p.texture == ("@photo/%d.png"):format(x - 1) and p.width == 64 and not p.file)
        \\    self:set_position(x, 0)
        \\    if x == 1 then assert(zigame.photo.take({width=64,height=64,save=false})) end
        \\  end)
        \\  assert(not zigame.photo.take({save="no"}))
        \\  assert(zigame.photo.take({width=64,height=64,save=false}))
        \\end
    );
    const actor = try scene.spawn("Pair",
        \\{"Transform":{},"Script":{"path":"scripts/pair.lua"}}
    );
    try session.ops().setPlayState(.playing);
    try session.ops().step(4);
    try noErrors(session);
    try testing.expectEqual(2, session.world.getComponent(actor, components.Transform).?.position[0]);
    try testing.expectError(error.FileNotFound, scene.tmp.dir.access(testing.io, "measured/.zigame/test-out/photos", .{}));
    // One that is saved needs no pause after them either.
    try testing.expect(photos.request(session, .{ .width = 64, .height = 64 }) == null);
}

test "player photo: two Image widgets show different frames with no file read, a third replaces the older one" {
    var scene = try Scene.init();
    defer scene.deinit();
    const cache = &scene.renderer.world.assets;
    const pictures = &scene.session.photos.album;
    const overlay = scene.renderer.overlay orelse return error.NoOverlay;
    overlay.photos = cache;
    defer overlay.photos = null;
    const left = pictures.keep(.{ .width = 1, .height = 1, .pixels = try std.heap.page_allocator.dupe(u8, &.{ 255, 128, 0, 255 }) });
    const right = pictures.keep(.{ .width = 1, .height = 1, .pixels = try std.heap.page_allocator.dupe(u8, &.{ 0, 0, 255, 255 }) });
    cache.showPhotos(pictures);
    const nodes = [_]@import("../ui/layout.zig").Node{
        .{ .kind = .image, .rect = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .color = .{ 1, 1, 1, 1 }, .texture = left, .fit = .stretch },
        .{ .kind = .image, .rect = .{ .x = 64, .y = 0, .w = 64, .h = 64 }, .color = .{ 1, 1, 1, 1 }, .texture = right, .fit = .stretch },
    };
    const device = scene.device;
    var target = try @import("world_renderer.zig").ColorTarget.create(device.device, 128, 64);
    defer target.deinit();
    for (0..2) |_| overlay.drawScreens(&nodes, target.view, 128, 64);
    const pixels = try headless.readback(testing.allocator, device.instance, device.device, device.queue, &target);
    defer testing.allocator.free(pixels);
    try testing.expect(pixels[(32 * 128 + 32) * 4] > 220 and pixels[(32 * 128 + 32) * 4 + 2] < 10);
    try testing.expectEqual(128, pixels[(32 * 128 + 32) * 4 + 1]);
    try testing.expect(pixels[(32 * 128 + 96) * 4] < 10 and pixels[(32 * 128 + 96) * 4 + 2] > 220);
    try testing.expectEqual(0, overlay.image_reads);
    try testing.expectEqualStrings(left, pictures.keep(.{ .width = 1, .height = 1, .pixels = try std.heap.page_allocator.dupe(u8, &.{ 0, 255, 0, 255 }) }));
    cache.showPhotos(pictures);
    try testing.expectEqual(255, pictures.images[1].?.pixels[2]);
}

const Window = struct {
    var root: []const u8 = "";
    var opened: std.atomic.Value(std.Thread.Id) = .init(0);

    fn pictures() ?[]const u8 {
        return if (root.len == 0) null else root;
    }

    fn reveal(io: std.Io, _: []const u8) bool {
        // The stand-in writes a line and waits for its input to end.
        // With ignored streams it exits straight away and is reaped here.
        defer opened.store(std.Thread.getCurrentId(), .release);
        const program = @import("../util/stand_in_testing.zig").path(std.heap.page_allocator, io) catch return false;
        defer std.heap.page_allocator.free(program);
        reaped = @import("../platform/photo_desktop.zig").revealWith(io, program, "until_told");
        return reaped;
    }

    var reaped: bool = false;

    fn attach(scene: *Scene) void {
        root = scene.root;
        reaped = false;
        opened.store(0, .release);
        scene.session.interactive_play = true;
        scene.session.photos.desktop = .{ .pictures = pictures, .reveal = reveal };
    }
};

test "player photo: a file manager that waits for the folder to close runs off the game thread" {
    var scene = try Scene.init();
    defer scene.deinit();
    Window.attach(&scene);
    defer Window.root = "";
    try testing.expectEqual(null, photos.request(scene.session, null));
    var opening: Patience = .start(testing.io, "the stand-in file manager to exit");
    while (Window.opened.load(.acquire) == 0) {
        _ = opening.due();
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    const opener = Window.opened.load(.acquire);
    try testing.expect(opener != 0 and opener != std.Thread.getCurrentId());
    try testing.expect(Window.reaped);
}

test "player photo: a photo of the window's own size fits on every screen" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    for ([_][2]u32{ .{ 3840, 2160 }, .{ 3840, 2560 }, .{ 5120, 1440 }, .{ 5120, 2160 }, .{ 5120, 2880 }, .{ 6016, 3384 }, .{ 2880, 5120 }, .{ 5120, 5120 } }) |size| {
        session.ui_width = size[0];
        session.ui_height = size[1];
        session.photos.reset();
        try testing.expectEqual(null, photos.request(session, .{}));
        const shot = session.photos.pending.?;
        try testing.expect(shot.width <= 4096 and shot.height <= 4096 and shot.width * shot.height <= 4096 * 2304);
        try testing.expect(shot.width == 4096 or shot.height == 4096 or shot.width * shot.height > 9400000 or shot.width == size[0]);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(shot.width * size[1])), @as(f64, @floatFromInt(shot.height * size[0])), @as(f64, @floatFromInt(@max(size[0], size[1]))));
    }
}

test "player photo: a step played again gives the same answers without another picture or folder" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    const first = photos.request(session, .{ .width = 64, .height = 64 });
    session.photos.reset();
    session.resimulating = true;
    defer session.resimulating = false;
    try testing.expectEqual(first == null, photos.request(session, .{ .width = 64, .height = 64 }) == null);
    try testing.expect(photos.request(session, .{ .save = false }) != null);
    try testing.expectEqual(null, photos.request(session, null));
    try testing.expect(photos.request(session, null) != null);
    try testing.expectEqual(null, session.photos.pending);
}

test "player photo: rollback restores both waits when play started in the middle" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    try session.ops().step(200);
    const Snapshot = @import("../net/state_snapshot.zig").StateSnapshot;
    const before = try Snapshot.capture(testing.allocator, session);
    defer before.destroy(session);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try session.ops().step(1);
    const after = try Snapshot.capture(testing.allocator, session);
    defer after.destroy(session);
    try before.restore(session);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try testing.expectEqual(null, photos.request(session, null));
    try after.restore(session);
    try testing.expect(photos.request(session, .{}) != null);
    try testing.expectEqual(null, photos.request(session, null));
    try session.ops().step(58);
    try testing.expect(photos.request(session, .{}) != null);
    try session.ops().step(1);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try session.ops().step(60);
    try testing.expect(photos.request(session, null) != null);
    try session.ops().step(1);
    try testing.expectEqual(null, photos.request(session, null));
}

test "player photo: a match that goes back past a photo gives its events again and takes no second picture" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    const ops = session.ops();
    const Snapshot = @import("../net/state_snapshot.zig").StateSnapshot;
    try scene.write("scripts/shot.lua",
        \\function on_start(self)
        \\  self.state.step, self.state.heard = 0, ""
        \\  zigame.on("photo_ready", function(p) self.state.heard = self.state.heard..p.texture end)
        \\  zigame.on("photo", function(p) self.state.heard = self.state.heard..p.file end)
        \\end
        \\function on_update(self)
        \\  self.state.step = self.state.step + 1
        \\  if self.state.step == 3 then assert(zigame.photo.take({width=32,height=32})) end
        \\  if self.state.step == 5 then self:set_position(#self.state.heard, 0) end
        \\end
    );
    const actor = try scene.spawn("Shot",
        \\{"Transform":{},"Script":{"path":"scripts/shot.lua"}}
    );
    try ops.setPlayState(.playing);
    try ops.step(2);
    const before = try Snapshot.capture(testing.allocator, session);
    defer before.destroy(session);
    try ops.step(3);
    try noErrors(session);
    const heard = session.world.getComponent(actor, components.Transform).?.position[0];
    try testing.expect(heard > album.names[0].len);
    const digest = session.stateDigest();
    const next = session.photos.album.next;
    try before.restore(session);
    session.resimulating = true;
    defer session.resimulating = false;
    try ops.step(3);
    try noErrors(session);
    try testing.expectEqual(heard, session.world.getComponent(actor, components.Transform).?.position[0]);
    try testing.expectEqual(digest, session.stateDigest());
    try testing.expectEqual(next, session.photos.album.next);
}

test "player photo: a slow window and its replay count the same shutter presses" {
    const harness = @import("../harness/harness.zig");
    var scene = try Scene.init();
    defer scene.deinit();
    Window.attach(&scene);
    defer Window.root = "";
    const session = scene.session;
    const ops = session.ops();
    try scene.write("scripts/count.lua",
        \\function on_update(self)
        \\  if zigame.input.pressed("p") and zigame.photo.take({width=32,height=32}) then
        \\    self.state.shots = (self.state.shots or 0) + 1
        \\    self:set_position(self.state.shots, 0)
        \\  end
        \\end
    );
    const actor = try scene.spawn("Count",
        \\{"Transform":{},"Script":{"path":"scripts/count.lua"}}
    );
    try ops.saveScene("scenes/main.json");
    var recording = try harness.Replay.init(testing.allocator, .{ .project = "Measured", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    session.setRecorder(&recording);
    defer session.setRecorder(null);
    try ops.setPlayState(.playing);
    for (0..60) |step| {
        if (step == 5 or step == 50) try ops.injectInput(.{ .kind = .key, .name = "p", .phase = .press, .frames = 1 });
        try ops.step(1);
        try std.Io.sleep(testing.io, .fromMilliseconds(25), .awake);
    }
    try noErrors(session);
    try recording.addDigest(session.frame, session.stateDigest());
    session.setRecorder(null);
    const text = try recording.toOwnedText(testing.allocator);
    defer testing.allocator.free(text);
    try scene.write("replays/photo.replay", text);
    const again = try ops.replay(testing.allocator, .{ .path = "replays/photo.replay" });
    defer Session.freeReplayResult(testing.allocator, again);
    try testing.expectEqual(null, again.diverged_frame);
    try testing.expectEqual(1, session.world.getComponent(actor, components.Transform).?.position[0]);
}

test "player photo: the time limit leaves a complete image and never applies to a replay" {
    var scene = try Scene.init();
    defer scene.deinit();
    Window.attach(&scene);
    defer Window.root = "";
    const session = scene.session;
    session.photos.desktop.?.sample_budget_ms = 0;
    _ = try scene.spawn("Ball",
        \\{"Transform":{},"MeshRenderer":{"mesh":"sphere","material":"orange"}}
    );
    try session.ops().step(1);
    const shot = @import("../scripting/photo_bindings.zig").Request{ .width = 128, .height = 96, .save = false };
    try testing.expectEqual(null, photos.request(session, shot));
    photos.finishFrame(session);
    try testing.expectEqual(8, scene.renderer.world.fur_sample);
    const short = session.photos.album.images[0].?.pixels;
    try session.ops().step(1);
    session.players.watched = true;
    try testing.expectEqual(null, photos.request(session, shot));
    photos.finishFrame(session);
    try testing.expectEqual(32, scene.renderer.world.fur_sample);
    const full = session.photos.album.images[1].?.pixels;
    try testing.expectEqual(128 * 96 * 4, short.len);
    try testing.expectEqual(full.len, short.len);
    var difference: usize = 0;
    for (short, full) |actual, reference| difference += @abs(@as(i16, actual) - reference);
    try testing.expect(difference < 4 * full.len);
}

test "player photo: a snapshot keeps the steps left and a fresh play starts with none" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    const ops = session.ops();
    try ops.step(142);
    try testing.expectEqual(null, photos.request(session, null));
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try ops.step(20);
    try ops.snapshot(.{ .name = "shots" });
    try ops.step(60);
    try ops.loadSnapshot("shots");
    try ops.step(39);
    try testing.expect(photos.request(session, null) != null);
    try testing.expect(photos.request(session, .{ .width = 32, .height = 32 }) != null);
    try ops.step(1);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try ops.step(59);
    try testing.expect(photos.request(session, null) != null);
    try ops.step(1);
    try testing.expectEqual(null, photos.request(session, null));
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try ops.step(1);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
}

test "player photo: the wait crosses an in-game level load even when the new scene starts at frame zero" {
    var scene = try Scene.init();
    defer scene.deinit();
    const session = scene.session;
    try session.ops().step(100);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
    try session.ops().step(20);
    const request = @import("../components/reactions.zig").SceneRequest.init("scenes/main.json", .replace).?;
    try testing.expect(@import("../ops/scene_ops.zig").perform(session, &request));
    try testing.expectEqual(0, session.frame);
    try session.ops().step(39);
    try testing.expect(photos.request(session, .{}) != null);
    try session.ops().step(1);
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32 }));
}

test "player photo: a writer left by another scene cannot change the next answer" {
    var scene = try Scene.init();
    defer scene.deinit();
    Window.attach(&scene);
    defer Window.root = "";
    const session = scene.session;
    try testing.expectEqual(null, photos.request(session, .{ .width = 64, .height = 64 }));
    photos.finishFrame(session);
    try testing.expect(session.photos.worker != null);
    session.photos.reset();
    try testing.expectEqual(null, photos.request(session, .{ .width = 32, .height = 32, .save = false }));
    photos.finishFrame(session);
    try testing.expectEqual(32, session.photos.album.images[0].?.width);
}
