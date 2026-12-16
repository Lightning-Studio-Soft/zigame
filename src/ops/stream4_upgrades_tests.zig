//! Stream 4 regression tests: pause freezing, camera projection/picking/shake,
//! mouse input & zero deadzone, animation queries/finish/BoneAttachment,
//! tilemap runtime edits + physics rebuild, particles burst_at/clear/count/GPU,
//! audio handle controls + bus pause, and UI widget mutation/fade/hover/events.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const wav = @import("../audio/wav.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const action_map_mod = @import("../runtime/action_map.zig");
const world_label = @import("../ui/world_label.zig");
const ui = @import("../ui/mod.zig");
const particles = @import("../particles/particles.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(two_d: bool) !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "stream4" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Stream4", .{ .git = false });
        errdefer project.deinit();

        const assets_dir = try std.fs.path.join(allocator, &.{ root, "assets" });
        defer allocator.free(assets_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, assets_dir);

        const wav_path = try std.fs.path.join(allocator, &.{ root, "assets", "tone.wav" });
        defer allocator.free(wav_path);
        try wav.writeBlip(allocator, wav_path, .{ .sample_rate = 48_000, .channels = 1 }, 2.0, 220);

        const glb_bytes = try anim_fixtures.walkerGlb(allocator);
        defer allocator.free(glb_bytes);
        try project.writeFile("assets/walker.glb", glb_bytes);
        try project.writeFile("assets/level.tiles", "0,-1,0\n0,0,0\n");
        try project.writeFile("ui/hud.json",
            \\{
            \\  "zigame_scene": 1,
            \\  "entities": [
            \\    {"id":1,"name":"Root","components":{"Screen":{"name":"hud","captures_input":false,"pauses_world":false}}},
            \\    {"id":2,"name":"ScoreText","parent":1,"components":{"Text":{"text":"Init"}}},
            \\    {"id":3,"name":"HpBar","parent":1,"components":{"Bar":{"max":100}}},
            \\    {"id":4,"name":"Icon","parent":1,"components":{"Image":{"texture":"assets/old.png"}}},
            \\    {"id":5,"name":"ActionBtn","parent":1,"components":{"Button":{"label":"Go","size":[200,50]}}}
            \\  ]
            \\}
        );
        try project.writeFile("ui/pause.json",
            \\{
            \\  "zigame_scene": 1,
            \\  "entities": [
            \\    {"id":1,"name":"PauseRoot","components":{"Screen":{"name":"pause","captures_input":true,"pauses_world":true}}},
            \\    {"id":2,"name":"ResumeBtn","parent":1,"components":{"Button":{"label":"Resume","anchor":"center","size":[240,60]}}}
            \\  ]
            \\}
        );
        project.deinit();

        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        if (two_d) try session.ops().setPhysicsSettings("{\"mode\":\"2d\"}");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Sandbox) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeScript(self: *Sandbox, rel: []const u8, body: []const u8) !void {
        const scripts_dir = try std.fs.path.join(allocator, &.{ self.root, "scripts" });
        defer allocator.free(scripts_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, scripts_dir);
        const full = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(full);
        const file = try std.Io.Dir.cwd().createFile(std.testing.io, full, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, body);
    }
};

test "pause screen freezes animation, particles, spinner, elapsed, and world audio" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(false);
    defer box.deinit();
    const ops = box.session.ops();

    _ = try ops.spawn(.{
        .name = "ScreensHost",
        .components_json = "{\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}]}}",
    });
    const walker = try ops.spawn(.{
        .name = "Walker",
        .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/walker.glb\"},\"Animator\":{\"clip\":\"Walk\",\"playing\":true,\"loop\":true}}",
    });
    const emitter = try ops.spawn(.{
        .name = "Sparks",
        .components_json = "{\"Transform\":{},\"ParticleEmitter\":{\"playing\":true,\"rate\":60,\"lifetime\":1.0,\"max_particles\":64}}",
    });
    const spinner = try ops.spawn(.{
        .name = "Wheel",
        .components_json = "{\"Transform\":{},\"Spinner\":{\"degrees_per_second\":120.0}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    try ops.step(10);

    const time_before = box.session.world.getComponent(walker, components.Animator).?.time;
    const elapsed_before = box.session.elapsed;
    const rot_before = box.session.world.getComponent(spinner, components.Transform).?.rotation;
    const parts_before = particles.aliveCount(&box.session.world, emitter);
    try expect(time_before > 0);
    try expect(elapsed_before > 0);
    try expect(parts_before > 0);

    // Pause the world with a pauses_world screen.
    try box.session.showScreenNamed("pause", false);
    try ops.step(20);

    const time_paused = box.session.world.getComponent(walker, components.Animator).?.time;
    const elapsed_paused = box.session.elapsed;
    const rot_paused = box.session.world.getComponent(spinner, components.Transform).?.rotation;
    const parts_paused = particles.aliveCount(&box.session.world, emitter);
    try expectApproxEqAbs(time_before, time_paused, 1e-6);
    try expectApproxEqAbs(elapsed_before, elapsed_paused, 1e-6);
    try expectApproxEqAbs(rot_before[1], rot_paused[1], 1e-6);
    try expectEqual(parts_before, parts_paused);
    if (box.session.audio) |sound| {
        try expect(sound.world_paused);
    }

    // Resume and verify simulation advances again.
    try expect(box.session.hideScreenNamed("pause"));
    try ops.step(10);
    try expect(box.session.world.getComponent(walker, components.Animator).?.time > time_paused);
    try expect(box.session.elapsed > elapsed_paused);
    if (box.session.audio) |sound| {
        try expect(!sound.world_paused);
    }
}

test "camera projection, screen_to_ray roundtrip (persp + ortho), viewport_size, and shake" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(false);
    defer box.deinit();
    box.session.ui_width = 1280;
    box.session.ui_height = 720;

    try box.writeScript("scripts/cam_test.lua",
        \\function on_start(self)
        \\  local vp = zigame.camera.viewport_size()
        \\  zigame.vars.set("vp_w", vp.width)
        \\  zigame.vars.set("vp_h", vp.height)
        \\  local scr = zigame.camera.world_to_screen({x = 2, y = 1, z = -5})
        \\  zigame.vars.set("on_screen", scr ~= nil and scr.on_screen)
        \\  local ray = zigame.camera.screen_to_ray(scr.x, scr.y)
        \\  -- Intersect ray with z = -5 plane and compare against (2, 1, -5).
        \\  local t = (-5 - ray.origin.z) / ray.direction.z
        \\  local hx = ray.origin.x + ray.direction.x * t
        \\  local hy = ray.origin.y + ray.direction.y * t
        \\  zigame.vars.set("err", math.abs(hx - 2) + math.abs(hy - 1))
        \\  zigame.camera.shake(0.5, 0.3)
        \\end
    );

    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"vp_w\",\"number\":0},{\"name\":\"vp_h\",\"number\":0},{\"name\":\"on_screen\",\"kind\":\"flag\",\"flag\":false},{\"name\":\"err\",\"number\":99}]}}",
    });
    const cam_entity = try ops.spawn(.{
        .name = "MainCam",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"Camera\":{\"active\":true,\"priority\":10,\"fov\":60,\"near\":0.1,\"far\":100}}",
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/cam_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    try ops.step(2);

    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expectEqual(@as(f64, 1280), vars.get("vp_w").?.number);
    try expectEqual(@as(f64, 720), vars.get("vp_h").?.number);
    try expect(vars.get("on_screen").?.flag);
    try expect(vars.get("err").?.number < 0.05);

    // Camera shake is active right after triggerShake and decays to zero after duration.
    const cam = box.session.world.getComponent(cam_entity, components.CameraComponent).?;
    try expect(cam.shake_duration > 0);
    const offset = cam.shakeOffset();
    try expect(@abs(offset[0]) + @abs(offset[1]) > 0);
    try ops.step(30);
    const settled = box.session.world.getComponent(cam_entity, components.CameraComponent).?.shakeOffset();
    try expectApproxEqAbs(@as(f32, 0), settled[0], 1e-5);
    try expectApproxEqAbs(@as(f32, 0), settled[1], 1e-5);

    // Orthographic screenToRay roundtrip.
    box.session.world.getComponentMut(cam_entity, components.CameraComponent).?.mode = .orthographic;
    box.session.world.getComponentMut(cam_entity, components.CameraComponent).?.ortho_size = 5.0;
    const ortho_view = world_label.activeCamera(&box.session.world).?;
    const p = world_label.project(ortho_view, .{ 3.0, -2.0, -4.0, 1 }, 1280, 720).?;
    try expect(p.on_screen);
    const ortho_ray = world_label.screenToRay(ortho_view, p.x, p.y, 1280, 720).?;
    try expectApproxEqAbs(@as(f32, 3.0), ortho_ray.origin[0], 0.05);
    try expectApproxEqAbs(@as(f32, -2.0), ortho_ray.origin[1], 0.05);

    // Read-only console eval can query camera.viewport_size().
    const eval_res = try ops.eval(allocator, .{ .source = "camera.viewport_size().width" });
    defer Session.freeEvalResult(allocator, eval_res);
    try std.testing.expectEqualStrings("", eval_res.err);
    try std.testing.expectEqualStrings("1280", eval_res.value);
}

test "mouse input axes, cursor lock/visibility, and zero mouse deadzone" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    // ActionMap dead_zone must NOT clamp tiny mouse deltas.
    var map = action_map_mod.ActionMap{};
    var act = action_map_mod.Action{ .kind = .axis, .dead_zone = 0.2 };
    @memcpy(act.name[0..6], "look_x");
    act.name_len = 6;
    try expect(act.bind(.axis, "mousedx", 1));
    map.actions[0] = act;
    map.count = 1;
    var snap = @import("../scripting/input.zig").InputSnapshot{};
    try snap.setAxis("mousedx", 0.015);
    map.apply(&snap);
    try expectApproxEqAbs(@as(f32, 0.015), snap.axis("look_x"), 1e-6);

    var box = try Sandbox.init(false);
    defer box.deinit();
    try box.writeScript("scripts/mouse_test.lua",
        \\function on_start(self)
        \\  zigame.input.set_cursor_locked(true)
        \\  zigame.input.set_cursor_visible(false)
        \\end
        \\function on_update(self, dt)
        \\  local pos = zigame.input.mouse_pos()
        \\  local d = zigame.input.mouse_delta()
        \\  local w = zigame.input.mouse_wheel()
        \\  zigame.vars.set("mx", pos.x)
        \\  zigame.vars.set("my", pos.y)
        \\  zigame.vars.set("dx", d.x)
        \\  zigame.vars.set("wheel", w)
        \\end
    );
    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"mx\",\"number\":0},{\"name\":\"my\",\"number\":0},{\"name\":\"dx\",\"number\":0},{\"name\":\"wheel\",\"number\":0}]}}",
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/mouse_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);

    const input = box.session.scriptInput().?;
    try input.setAxis("MouseX", 320);
    try input.setAxis("MouseY", 180);
    try input.setAxis("mousedx", 12.5);
    try input.setAxis("MouseWheel", 2.0);
    try ops.step(1);

    try expect(box.session.cursor_locked);
    try expect(!box.session.cursor_visible);
    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expectEqual(@as(f64, 320), vars.get("mx").?.number);
    try expectEqual(@as(f64, 180), vars.get("my").?.number);
    try expectEqual(@as(f64, 12.5), vars.get("dx").?.number);
    try expectEqual(@as(f64, 2.0), vars.get("wheel").?.number);
}

test "animation queries, animation_finished event, and BoneAttachment follow animated bone" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(false);
    defer box.deinit();

    try box.writeScript("scripts/anim_test.lua",
        \\function on_start(self)
        \\  local w = zigame.world.find("Walker")
        \\  zigame.vars.set("dur", zigame.animation.duration(w, "Walk") or -1)
        \\  zigame.vars.set("clips", #zigame.animation.clips(w))
        \\  zigame.on("animation_finished", function(ev)
        \\    zigame.vars.set("finished_clip", ev.clip)
        \\    zigame.vars.set("finished_count", zigame.vars.get("finished_count") + 1)
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  local w = zigame.world.find("Walker")
        \\  zigame.vars.set("is_fin", zigame.animation.is_finished(w))
        \\  local bt = zigame.animation.bone_transform(w, "Hips")
        \\  if bt then zigame.vars.set("hips_z", bt.position.z) end
        \\end
    );

    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"dur\",\"number\":0},{\"name\":\"clips\",\"number\":0},{\"name\":\"finished_count\",\"number\":0},{\"name\":\"finished_clip\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"is_fin\",\"kind\":\"flag\",\"flag\":false},{\"name\":\"hips_z\",\"number\":0}]}}",
    });
    const walker = try ops.spawn(.{
        .name = "Walker",
        .components_json = "{\"Transform\":{\"position\":[0,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/walker.glb\"},\"Animator\":{\"clip\":\"Walk\",\"playing\":true,\"loop\":false,\"speed\":2.0}}",
    });
    var attach_json: [256]u8 = undefined;
    const attach_str = try std.fmt.bufPrint(&attach_json, "{{\"Transform\":{{}},\"BoneAttachment\":{{\"target\":{d},\"bone\":\"Hips\",\"offset\":[0,0.5,0]}}}}", .{walker});
    const sword = try ops.spawn(.{
        .name = "Sword",
        .components_json = attach_str,
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/anim_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);

    // 1s clip at 2x speed finishes at 0.5s (30 ticks at 60Hz); step 40 ticks so
    // the queued animation_finished event is delivered too.
    try ops.step(40);

    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expectApproxEqAbs(@as(f64, 1.0), vars.get("dur").?.number, 1e-4);
    try expectEqual(@as(f64, 3), vars.get("clips").?.number);
    try expect(vars.get("is_fin").?.flag);
    try expectEqual(@as(f64, 1), vars.get("finished_count").?.number);
    try std.testing.expectEqualStrings("Walk", vars.get("finished_clip").?.getText());
    // At t = 1.0s of Walk, Hips moved to (0, 1, 2); Sword has offset (0, 0.5, 0) -> (0, 1.5, 2).
    try expectApproxEqAbs(@as(f64, 2.0), vars.get("hips_z").?.number, 0.05);
    const sword_pos = box.session.world.getComponent(sword, components.Transform).?.position;
    try expectApproxEqAbs(@as(f32, 1.5), sword_pos[1], 0.05);
    try expectApproxEqAbs(@as(f32, 2.0), sword_pos[2], 0.05);
}

test "tilemap runtime get/set/coord roundtrip updates Box2D colliders live" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(true);
    defer box.deinit();

    try box.writeScript("scripts/tile_test.lua",
        \\function on_start(self)
        \\  local tm = zigame.world.find("Level")
        \\  zigame.vars.set("before", zigame.tilemap.get(tm, 1, 0) or -99)
        \\  local wp = zigame.tilemap.cell_to_world(tm, 1, 0)
        \\  local cell = zigame.tilemap.world_to_cell(tm, wp)
        \\  zigame.vars.set("rt_ok", cell.col == 1 and cell.row == 0)
        \\  -- Raycast down into empty cell (1,0) centered at x=1.5, y=-0.5 should miss above row 1.
        \\  local h1 = zigame.physics.raycast({x = 1.5, y = 1.0, z = 0}, {x = 0, y = -1, z = 0}, 1.6)
        \\  zigame.vars.set("hit_before", h1 ~= nil)
        \\  -- Place a solid tile at (1, 0)!
        \\  zigame.tilemap.set(tm, 1, 0, 0)
        \\  zigame.vars.set("after", zigame.tilemap.get(tm, 1, 0) or -99)
        \\end
        \\function on_update(self, dt)
        \\  local h2 = zigame.physics.raycast({x = 1.5, y = 1.0, z = 0}, {x = 0, y = -1, z = 0}, 1.6)
        \\  zigame.vars.set("hit_after", h2 ~= nil)
        \\end
    );

    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"before\",\"number\":-99},{\"name\":\"after\",\"number\":-99},{\"name\":\"rt_ok\",\"kind\":\"flag\",\"flag\":false},{\"name\":\"hit_before\",\"kind\":\"flag\",\"flag\":true},{\"name\":\"hit_after\",\"kind\":\"flag\",\"flag\":false}]}}",
    });
    _ = try ops.spawn(.{
        .name = "Level",
        .components_json = "{\"Transform\":{},\"Tilemap\":{\"map\":\"assets/level.tiles\",\"cell_size\":[1,1],\"solid\":\"filled\"}}",
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/tile_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    try ops.step(3);

    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expectEqual(@as(f64, -1), vars.get("before").?.number);
    try expectEqual(@as(f64, 0), vars.get("after").?.number);
    try expect(vars.get("rt_ok").?.flag);
    try expect(!vars.get("hit_before").?.flag);
    try expect(vars.get("hit_after").?.flag);
}

test "particles burst_at, clear, count, and GPU burst/clear sequences" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(false);
    defer box.deinit();

    try box.writeScript("scripts/part_test.lua",
        \\function on_start(self)
        \\  local cpu = zigame.world.find("CpuEm")
        \\  local gpu = zigame.world.find("GpuEm")
        \\  zigame.particles.burst_at(cpu, {x = 4, y = 2, z = 1}, 12)
        \\  zigame.vars.set("after_burst", zigame.particles.count(cpu))
        \\  zigame.particles.clear(cpu)
        \\  zigame.vars.set("after_clear", zigame.particles.count(cpu))
        \\  zigame.particles.burst_at(gpu, {x = 0, y = 0, z = 0}, 25)
        \\  zigame.particles.clear(gpu)
        \\end
    );

    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[{\"name\":\"after_burst\",\"number\":0},{\"name\":\"after_clear\",\"number\":99}]}}",
    });
    _ = try ops.spawn(.{
        .name = "CpuEm",
        .components_json = "{\"Transform\":{},\"ParticleEmitter\":{\"playing\":false,\"burst\":5,\"lifetime\":2.0,\"max_particles\":64}}",
    });
    const gpu_em = try ops.spawn(.{
        .name = "GpuEm",
        .components_json = "{\"Transform\":{},\"ParticleEmitter\":{\"simulation\":\"gpu\",\"playing\":false,\"burst\":10,\"max_particles\":128}}",
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/part_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    try ops.step(1);

    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expectEqual(@as(f64, 12), vars.get("after_burst").?.number);
    try expectEqual(@as(f64, 0), vars.get("after_clear").?.number);
    const em = box.session.world.getComponent(gpu_em, components.ParticleEmitter).?;
    try expectEqual(@as(u32, 1), em.gpu_burst_seq);
    try expectEqual(@as(u32, 1), em.gpu_clear_seq);
}

test "audio handle controls, bus pause/volume, and UI widget scripting + events + hover" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init(false);
    defer box.deinit();

    try box.writeScript("scripts/audio_ui_test.lua",
        \\function on_start(self)
        \\  -- Audio handle lifecycle & bus pause/volume.
        \\  local h = zigame.audio.play("assets/tone.wav", {volume = 0.8, bus = "sfx"})
        \\  zigame.vars.set("handle", h)
        \\  zigame.vars.set("playing_1", zigame.audio.is_playing(h))
        \\  zigame.audio.set_paused(h, true)
        \\  zigame.vars.set("playing_paused", zigame.audio.is_playing(h))
        \\  zigame.audio.set_volume(h, 0.5)
        \\  zigame.audio.set_pitch(h, 1.2)
        \\  zigame.audio.set_position(h, {x = 1, y = 2, z = 3})
        \\  zigame.audio.set_paused(h, false)
        \\  zigame.vars.set("playing_resumed", zigame.audio.is_playing(h))
        \\  zigame.audio.stop(h)
        \\  zigame.vars.set("playing_stopped", zigame.audio.is_playing(h))
        \\  zigame.audio.set_bus_volume("music", 0.4)
        \\  zigame.vars.set("music_vol", zigame.audio.get_bus_volume("music") or -1)
        \\  zigame.audio.set_bus_paused("sfx", true)
        \\  zigame.vars.set("sfx_paused", zigame.audio.is_bus_paused("sfx"))
        \\  zigame.audio.set_bus_paused("sfx", false)
        \\
        \\  -- UI dynamic widget mutations, fade, and lifecycle events.
        \\  zigame.on("screen_shown", function(ev)
        \\    zigame.vars.set("shown_ev", ev.screen)
        \\  end)
        \\  zigame.on("screen_hidden", function(ev)
        \\    zigame.vars.set("hidden_ev", ev.screen)
        \\  end)
        \\  zigame.ui.show("hud")
        \\  zigame.ui.set_text("hud", "ScoreText", "Score: 999")
        \\  zigame.vars.set("read_text", zigame.ui.get_text("hud", "ScoreText") or "")
        \\  zigame.ui.set_bar("HpBar", 25, 200)
        \\  zigame.ui.set_visible("Icon", false)
        \\  zigame.ui.set_image("Icon", "assets/new.png")
        \\  zigame.ui.set_focus("hud", "ActionBtn")
        \\  zigame.vars.set("focused", zigame.ui.focus("hud") or "")
        \\  zigame.ui.fade(0.75, 0.5)
        \\end
    );

    const ops = box.session.ops();
    _ = try ops.spawn(.{
        .name = "ScreensHost",
        .components_json = "{\"Screens\":{\"screens\":[{\"name\":\"hud\",\"path\":\"ui/hud.json\"},{\"name\":\"pause\",\"path\":\"ui/pause.json\"}]}}",
    });
    _ = try ops.spawn(.{
        .name = "Vars",
        .components_json = "{\"Variables\":{\"vars\":[" ++
            "{\"name\":\"handle\",\"number\":0}," ++
            "{\"name\":\"playing_1\",\"kind\":\"flag\",\"flag\":false}," ++
            "{\"name\":\"playing_paused\",\"kind\":\"flag\",\"flag\":true}," ++
            "{\"name\":\"playing_resumed\",\"kind\":\"flag\",\"flag\":false}," ++
            "{\"name\":\"playing_stopped\",\"kind\":\"flag\",\"flag\":true}," ++
            "{\"name\":\"music_vol\",\"number\":0}," ++
            "{\"name\":\"sfx_paused\",\"kind\":\"flag\",\"flag\":false}," ++
            "{\"name\":\"read_text\",\"kind\":\"text\",\"text\":\"\"}," ++
            "{\"name\":\"focused\",\"kind\":\"text\",\"text\":\"\"}," ++
            "{\"name\":\"shown_ev\",\"kind\":\"text\",\"text\":\"\"}," ++
            "{\"name\":\"hidden_ev\",\"kind\":\"text\",\"text\":\"\"}" ++
            "]}}",
    });
    _ = try ops.spawn(.{
        .name = "Driver",
        .components_json = "{\"Script\":{\"path\":\"scripts/audio_ui_test.lua\"}}",
    });
    try ops.saveScene("scenes/main.json");
    try ops.setPlayState(.playing);
    try ops.step(2);

    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try expect(vars.get("handle").?.number >= 1);
    try expect(vars.get("playing_1").?.flag);
    try expect(!vars.get("playing_paused").?.flag);
    try expect(vars.get("playing_resumed").?.flag);
    try expect(!vars.get("playing_stopped").?.flag);
    try expectApproxEqAbs(@as(f64, 0.4), vars.get("music_vol").?.number, 1e-4);
    try expect(vars.get("sfx_paused").?.flag);
    try std.testing.expectEqualStrings("Score: 999", vars.get("read_text").?.getText());
    try std.testing.expectEqualStrings("ActionBtn", vars.get("focused").?.getText());
    try std.testing.expectEqualStrings("hud", vars.get("shown_ev").?.getText());
    // Fade progressed smoothly above 0 toward 0.75.
    try expect(box.session.scene_fade.level > 0 and box.session.scene_fade.target == 0.75);
    // Scripted bar values survive per-frame binding resolution.
    const hud_inst = box.session.screens.find("hud").?;
    const bar_ent = hud_inst.world.entitiesWith(components.Bar)[0];
    const bar = hud_inst.world.getComponent(bar_ent, components.Bar).?;
    try expectApproxEqAbs(@as(f32, 25), bar.value, 1e-4);
    try expectApproxEqAbs(@as(f32, 200), bar.max, 1e-4);

    // Read-only console eval must allow `ui.focus("hud")` and `ui.get_text("hud", "ScoreText")`!
    const eval_focus = try ops.eval(allocator, .{ .source = "ui.focus(\"hud\")" });
    defer Session.freeEvalResult(allocator, eval_focus);
    try std.testing.expectEqualStrings("", eval_focus.err);
    try std.testing.expectEqualStrings("\"ActionBtn\"", eval_focus.value);

    const eval_text = try ops.eval(allocator, .{ .source = "ui.get_text(\"hud\", \"ScoreText\")" });
    defer Session.freeEvalResult(allocator, eval_text);
    try std.testing.expectEqualStrings("", eval_text.err);
    try std.testing.expectEqualStrings("\"Score: 999\"", eval_text.value);

    // Hiding the screen delivers `screen_hidden` to Lua on the next tick.
    try expect(box.session.hideScreenNamed("hud"));
    try ops.step(2);
    try std.testing.expectEqualStrings("hud", components.variables_mod.tableConst(&box.session.world).?.get("hidden_ev").?.getText());

    // Hover state updates on Button when pointer is over it.
    try box.session.showScreenNamed("pause", false);
    const pause_inst = box.session.screens.find("pause").?;
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try ui.layout.layout(allocator, &pause_inst.world, .{
        .width = 1280,
        .height = 720,
        .theme = &box.session.theme,
        .focus = pause_inst.focus,
    }, &nodes);
    var outcome = ui.stack.Outcome{};
    ui.stack.handleInput(pause_inst, nodes.items, .{ .pointer = .{ 640, 360 }, .pointer_moved = true }, &box.session.registry, &box.session.world, &box.session.bus, &outcome);
    const btn_ent = pause_inst.world.entitiesWith(components.Button)[0];
    try expect(pause_inst.world.getComponent(btn_ent, components.Button).?.hovered);
    // Moving pointer away clears hover.
    ui.stack.handleInput(pause_inst, nodes.items, .{ .pointer = .{ 5, 5 }, .pointer_moved = true }, &box.session.registry, &box.session.world, &box.session.bus, &outcome);
    try expect(!pause_inst.world.getComponent(btn_ent, components.Button).?.hovered);
}
