//! **The free clean-up in Blender** (`tripo_clean`, D44 → 3; docs/ASSETS.md →
//! "Tripo"): a downloaded job's FBX or GLB made into a GLB zigame imports.
//!
//! With the fake Tripo and the fake Blender: a character job runs from the
//! sheet to an imported GLB — generate, poll, download (Tripo sends a quad
//! model as FBX), clean, import — and the refusals on the way. Without the
//! clean-up the same FBX comes in too: `tripo_fbx_tests.zig`, where its reader is.
//!
//! With a REAL Blender (skipped when none is found, like the art tests): a
//! quad FBX at the wrong place and in centimetres comes out a GLB in metres
//! with its feet at the origin, the quads kept in the `.blend` beside it (which
//! `art_check_mesh` reads), and a GLB split at its UV seams comes out welded.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const tripo = @import("../tripo/mod.zig");
const fake = @import("../tripo/fake_tripo.zig");
const fixture = @import("gate23/fixture.zig");
const discover = @import("../blender/discover.zig");
const gltf = @import("../assets/gltf.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const now: i64 = 1_794_477_845;
/// What a binary FBX starts with; the fake serves this as a quad model.
const fbx_bytes = "Kaydara FBX Binary  \x00\x1a\x00\xe8\x1c\x00\x00 a stand-in";

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, haystack, needle) != null) return true;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return false;
}

/// A project in a temporary folder, a fake Tripo, and a scratch home for
/// Blender's environment.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    /// Blender's environment in the sandbox: the fake's folder (the PATH), a
    /// home, a tools folder, and a folder with no Blender in it.
    bin: []u8,
    home: []u8,
    tools: []u8,
    empty: []u8,
    session: *Session,
    tripo: fake.FakeTripo = .{},

    fn init(self: *Scratch, git: bool) !void {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const base = buffer[0..length];
        var paths: [6][]u8 = undefined;
        var made: usize = 0;
        errdefer for (paths[0..made]) |path| allocator.free(path);
        for ([_][]const u8{ "", "proj", "bin", "home", "tools", "empty" }, &paths) |name, *path| {
            path.* = try std.fs.path.join(allocator, &.{ base, name });
            made += 1;
        }
        for (paths[3..6]) |path| try Dir.cwd().createDirPath(io, path);
        if (git) {
            try test_project.createWithGit(paths[1], "empty", "TripoClean");
        } else {
            var project = try Project.createWithOptions(allocator, paths[1], "empty", "TripoClean", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, io, paths[1]);
        errdefer session.deinit();
        self.* = .{ .tmp = tmp, .base = paths[0], .root = paths[1], .bin = paths[2], .home = paths[3], .tools = paths[4], .empty = paths[5], .session = session };
        session.asset_host.fetcher = self.tripo.fetcher();
        session.tripo_host.now = now;
    }

    fn deinit(self: *Scratch) void {
        self.session.deinit();
        for ([_][]u8{ self.base, self.root, self.bin, self.home, self.tools, self.empty }) |path| allocator.free(path);
        self.tmp.cleanup();
    }

    /// Blender looked for on `path` alone.
    fn blenderOn(self: *Scratch, path: []const u8) void {
        self.session.blender_host = .{
            .env = .{ .path = path, .home = self.home, .app_data = self.home, .local_app_data = self.home, .xdg_config_home = self.home, .xdg_data_home = self.home, .tools_dir = self.tools },
            .synchronous_exports = true,
        };
    }

    fn ops(self: *Scratch) api.Ops {
        return self.session.ops();
    }

    fn under(self: *const Scratch, name: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.base, name });
    }

    /// The fake Blender, alone on the PATH Blender is looked for on.
    fn fakeBlender(self: *Scratch) !void {
        const made = try fixture.writeFakeBlender(allocator, self.bin, .{});
        allocator.free(made);
        self.blenderOn(self.bin);
    }

    /// A downloaded job as `tripo_download` leaves it.
    fn downloaded(self: *Scratch, name: []const u8, model: []const u8) !void {
        const record: tripo.job.Job = .{
            .name = name,
            .preset = "character",
            .endpoint = tripo.presets.views_endpoint,
            .options = tripo.presets.find("character").?.options,
            .task_id = "task_1",
            .status = "downloaded",
            .credits_used = 30,
            .model = model,
        };
        const text = try tripo.job.render(allocator, record);
        defer allocator.free(text);
        const rel = try tripo.job.pathOf(allocator, name);
        defer allocator.free(rel);
        try self.session.project.writeFile(rel, text);
    }

    fn job(self: *Scratch, arena: std.mem.Allocator, name: []const u8) !tripo.job.Job {
        const rel = try tripo.job.pathOf(allocator, name);
        defer allocator.free(rel);
        const text = try self.session.project.readFile(allocator, rel, 1 << 20);
        defer allocator.free(text);
        return tripo.job.parse(arena, text);
    }
};

/// A four-view sheet: four figures side by side on transparency.
fn sheetPicture() ![]u8 {
    const width: u32 = 2048;
    const height: u32 = 600;
    const pixels = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    const columns = [_][2]u32{ .{ 100, 300 }, .{ 600, 700 }, .{ 1100, 1300 }, .{ 1600, 1700 } };
    for (columns) |column| {
        var y: u32 = 50;
        while (y < 550) : (y += 1) {
            var x = column[0];
            while (x < column[1]) : (x += 1) {
                const at = (y * width + x) * 4;
                pixels[at..][0..4].* = .{ 200, 120, 60, 255 };
            }
        }
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

test "tripo character job from the sheet to an imported GLB: the FBX Tripo sends is cleaned in Blender, then imported" {
    var scratch: Scratch = undefined;
    try scratch.init(true);
    defer scratch.deinit();
    try scratch.fakeBlender();
    const key_file = try scratch.under("config/zigame/tripo.json");
    defer allocator.free(key_file);
    try tripo.key.save(allocator, blocking_io.io(), key_file, "tsk_test_key");
    scratch.session.tripo_host.key_file = key_file;
    scratch.tripo.model_bytes = fbx_bytes;
    {
        const bytes = try sheetPicture();
        defer allocator.free(bytes);
        try scratch.session.project.writeFile("art/refs/hero_sheet.png", bytes);
    }
    const pictures: api.TripoPicturesRequest = .{ .preset = "character", .sheet = "art/refs/hero_sheet.png", .job = "hero" };
    var plan = try scratch.ops().tripoCheck(allocator, pictures);
    defer plan.deinit();
    try expectEqualStrings("", plan.refused);
    var sent = try scratch.ops().tripoGenerate(allocator, .{ .pictures = pictures, .summary = plan.summary });
    defer sent.deinit();
    try expectEqualStrings("", sent.refused);
    for (0..3) |_| {
        var polled = try scratch.ops().tripoPoll(allocator, .{ .job = "hero" });
        polled.deinit();
    }

    // The download is FBX: import takes it, and the clean-up is offered for a
    // computer that has Blender.
    var got = try scratch.ops().tripoDownload(allocator, .{ .job = "hero" });
    defer got.deinit();
    try expectEqualStrings("", got.refused);
    try expectEqualStrings("art/tripo/hero/hero.fbx", got.files[0]);
    try expect(contains(got.next, "tripo_clean job=hero"));
    try expect(contains(got.next, "if Blender is on this machine"));

    // The clean-up: Blender (the fake copies its cube to `--out`) writes the
    // GLB, which the engine reads back.
    var cleaned = try scratch.ops().tripoClean(allocator, .{ .job = "hero" });
    defer cleaned.deinit();
    try expectEqualStrings("", cleaned.refused);
    try expectEqualStrings("cleaned", cleaned.status);
    try expectEqualStrings("art/tripo/hero/clean/hero.glb", cleaned.files[0]);
    try expect(cleaned.clean != null);
    try expect(cleaned.clean.?.primitives > 0);
    try expect(contains(cleaned.next, "tripo_import"));
    try expect(contains(cleaned.next, "art_check_mesh"));
    try expect(scratch.session.project.exists("art/tripo/hero/clean/hero.glb"));
    // No GPU in this session: the clean stands, and its answer says why
    // there are no pictures of it (a renderer draws them: below).
    try expect(cleaned.views != null);
    try expect(contains(cleaned.views.?.refused, "no renderer"));
    try expectEqual(@as(usize, 0), cleaned.views.?.paths.len);
    // The job asked Blender for the clean-up script, headless, on the FBX.
    {
        const calls_path = try scratch.under("bin/" ++ fixture.calls_file);
        defer allocator.free(calls_path);
        const calls = try Dir.cwd().readFileAlloc(io, calls_path, allocator, .limited(1 << 20));
        defer allocator.free(calls);
        try expect(contains(calls, "--background"));
        try expect(contains(calls, "hero.blend"));
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const record = try scratch.job(arena_state.allocator(), "hero");
    try expectEqualStrings("cleaned", record.status);
    try expectEqualStrings("art/tripo/hero/clean/hero.glb", record.cleaned);
    // The fake saves no .blend, so none is recorded (a real one is: below).
    try expectEqualStrings("", record.blend);
    try expectEqualStrings("art/tripo/hero/hero.fbx", record.model);
    // Poll and download now answer from the file, asking Tripo nothing.
    const polls = scratch.tripo.polls;
    var again = try scratch.ops().tripoDownload(allocator, .{ .job = "hero" });
    defer again.deinit();
    try expectEqualStrings("cleaned", again.status);
    try expectEqual(polls, scratch.tripo.polls);

    // Import takes the cleaned GLB, under the job's own name.
    var imported = try scratch.ops().tripoImport(allocator, .{ .job = "hero" });
    defer imported.deinit();
    try expectEqualStrings("", imported.refused);
    try expectEqualStrings("assets/models/tripo/hero.glb", imported.files[0]);
    try expect(scratch.session.project.exists("assets/models/tripo/hero.glb"));
    const after = try scratch.job(arena_state.allocator(), "hero");
    try expectEqualStrings("imported", after.status);
    try expectEqualStrings("art/tripo/hero/clean/hero.glb", after.cleaned);
}

/// A renderer that draws every picture one colour, and counts them: enough
/// for the views' files and names (their pixels are the GPU test's,
/// `asset_render_gpu_tests.zig`).
const FlatRenderer = struct {
    calls: u32 = 0,

    fn renderer(self: *FlatRenderer) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render };

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = world;
        _ = camera;
        _ = time;
        const self: *FlatRenderer = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        for (0..@as(usize, width) * height) |index| pixels[index * 4 ..][0..4].* = .{ 200, 120, 60, 255 };
        return pixels;
    }
};

test "tripo clean draws the cleaned model the engine's way before import: the views and the sheet the answer names are there" {
    var scratch: Scratch = undefined;
    try scratch.init(false);
    defer scratch.deinit();
    try scratch.fakeBlender();
    var flat: FlatRenderer = .{};
    scratch.session.setRenderer(flat.renderer());
    try scratch.session.project.writeFile("art/tripo/hero/hero.fbx", fbx_bytes);
    try scratch.downloaded("hero", "art/tripo/hero/hero.fbx");

    var cleaned = try scratch.ops().tripoClean(allocator, .{ .job = "hero" });
    defer cleaned.deinit();
    try expectEqualStrings("", cleaned.refused);
    try expectEqualStrings("cleaned", cleaned.status);
    const views = cleaned.views orelse return error.TestExpectedViews;
    try expectEqualStrings("", views.refused);
    // Three-quarter first (the face and a side at once), then front, left
    // and back, each its own picture under the job's own views folder.
    try expectEqual(@as(usize, 4), views.views.len);
    try expectEqualStrings("three_quarter", views.views[0]);
    try expectEqualStrings("front", views.views[1]);
    try expectEqualStrings(".zigame/captures/views/tripo-hero/three_quarter.png", views.paths[0]);
    try expectEqualStrings(".zigame/captures/views/tripo-hero/front.png", views.paths[1]);
    for (views.paths) |path| try expect(scratch.session.project.exists(path));
    try expectEqualStrings(".zigame/captures/views/tripo-hero/sheet.png", views.sheet);
    try expect(scratch.session.project.exists(views.sheet));
    try expectEqual(@as(u32, 4), flat.calls);
    // The sheet's bytes ride along for the door that shows it, and the next
    // step says to look at it before import.
    const sheet = try scratch.session.project.readFile(allocator, views.sheet, 16 << 20);
    defer allocator.free(sheet);
    try expectEqualStrings(sheet, cleaned.views_png);
    try expect(contains(cleaned.next, views.sheet));
    try expect(contains(cleaned.next, "tripo_import"));
    // Pictures are not project files: the job lists what it wrote.
    for (cleaned.files) |file| try expect(!std.mem.startsWith(u8, file, ".zigame/"));
}

test "tripo clean refuses a job with nothing downloaded, one that ended, a model outside the project, and no Blender" {
    var scratch: Scratch = undefined;
    try scratch.init(false);
    defer scratch.deinit();

    var none = try scratch.ops().tripoClean(allocator, .{ .job = "ghost" });
    defer none.deinit();
    try expect(contains(none.refused, "there is no job ghost"));

    try scratch.downloaded("early", "");
    var early = try scratch.ops().tripoClean(allocator, .{ .job = "early" });
    defer early.deinit();
    try expect(contains(early.refused, "tripo_download it first"));

    try scratch.downloaded("away", "../outside.fbx");
    var away = try scratch.ops().tripoClean(allocator, .{ .job = "away" });
    defer away.deinit();
    try expect(contains(away.refused, "outside the project"));

    // No Blender on this PATH: the sentence says how to set it up.
    try scratch.session.project.writeFile("art/tripo/hero/hero.fbx", fbx_bytes);
    try scratch.downloaded("hero", "art/tripo/hero/hero.fbx");
    scratch.blenderOn(scratch.empty);
    var unset = try scratch.ops().tripoClean(allocator, .{ .job = "hero" });
    defer unset.deinit();
    try expect(contains(unset.refused, "Blender"));
    try expect(!scratch.session.project.exists("art/tripo/hero/clean/hero.glb"));

    // A Blender that fails: its words, and nothing recorded as cleaned.
    try scratch.fakeBlender();
    try fixture.makeFail(allocator, scratch.bin);
    var failed = try scratch.ops().tripoClean(allocator, .{ .job = "hero" });
    defer failed.deinit();
    try expect(contains(failed.refused, "Blender"));
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try expectEqualStrings("downloaded", (try scratch.job(arena_state.allocator(), "hero")).status);
}

test "adversarial: untrusted session refuses tripo_clean, tripo_poll, tripo_download and tripo_generate" {
    var scratch: Scratch = undefined;
    try scratch.init(false);
    defer scratch.deinit();
    try scratch.fakeBlender();
    const key_file = try scratch.under("config/zigame/tripo.json");
    defer allocator.free(key_file);
    try tripo.key.save(allocator, blocking_io.io(), key_file, "tsk_test_key");
    scratch.session.tripo_host.key_file = key_file;
    try scratch.session.project.writeFile("art/tripo/hero/hero.fbx", fbx_bytes);
    try scratch.downloaded("hero", "art/tripo/hero/hero.fbx");
    scratch.session.trusted = false;

    var cleaned = try scratch.ops().tripoClean(allocator, .{ .job = "hero" });
    defer cleaned.deinit();
    try expect(cleaned.refused.len > 0);
    try expect(!scratch.session.project.exists("art/tripo/hero/clean/hero.glb"));

    // A generating job in an untrusted folder must not hit the network on poll or download.
    const running_record: tripo.job.Job = .{
        .name = "beacon",
        .preset = "prop",
        .endpoint = tripo.presets.image_endpoint,
        .options = tripo.presets.find("prop").?.options,
        .task_id = "task_untrusted",
        .status = "running",
    };
    const running_text = try tripo.job.render(allocator, running_record);
    defer allocator.free(running_text);
    try scratch.session.project.writeFile("art/tripo/beacon/job.json", running_text);
    const polls_before = scratch.tripo.polls;
    const downloads_before = scratch.tripo.downloads;
    var polled = try scratch.ops().tripoPoll(allocator, .{ .job = "beacon" });
    defer polled.deinit();
    try expect(polled.refused.len > 0);
    var got = try scratch.ops().tripoDownload(allocator, .{ .job = "beacon" });
    defer got.deinit();
    try expect(got.refused.len > 0);
    try expectEqual(polls_before, scratch.tripo.polls);
    try expectEqual(downloads_before, scratch.tripo.downloads);
}

// ─── With a real Blender ──────────────────────────────────────────────────

fn realBlender() !?discover.Found {
    var env = try discover.ProcessEnv.init(allocator);
    defer env.deinit();
    return discover.find(allocator, io, env.env());
}

/// Makes the stand-ins for Tripo's downloads with Blender's own exporters: a
/// box figure of quads, 0.5 x 0.3 x 1.7 m, standing 5 m up and 3 m aside,
/// written as a GLB in metres (which splits its vertices at the UV seams) and
/// then as an FBX in centimetres (the scene's unit 0.01 m, the figure 170
/// units tall: the file says so, and Blender's importer scales it by 0.01).
const make_downloads =
    \\import os
    \\from mathutils import Matrix
    \\lib = zigame.lib
    \\lib.clear_scene()
    \\bpy.ops.mesh.primitive_cube_add(size=1.0)
    \\obj = bpy.context.active_object
    \\obj.name = "TripoFigure"
    \\bpy.ops.object.mode_set(mode="EDIT")
    \\bpy.ops.mesh.subdivide(number_cuts=3)
    \\bpy.ops.uv.smart_project()
    \\bpy.ops.object.mode_set(mode="OBJECT")
    \\obj.scale = (0.5, 0.3, 1.7)
    \\obj.location = (3.0, -2.0, 5.0)
    \\bpy.ops.object.transform_apply(location=False, rotation=False, scale=True)
    \\folder = os.path.join(zigame.project, "art", "tripo")
    \\for job in ("fig", "seams"):
    \\    os.makedirs(os.path.join(folder, job), exist_ok=True)
    \\bpy.ops.export_scene.gltf(filepath=os.path.join(folder, "seams", "seams.glb"), export_format="GLB")
    \\obj.data.transform(Matrix.Scale(100.0, 4))
    \\obj.location = (300.0, -200.0, 500.0)
    \\bpy.context.scene.unit_settings.scale_length = 0.01
    \\bpy.ops.export_scene.fbx(filepath=os.path.join(folder, "fig", "fig.fbx"), apply_unit_scale=True, object_types={"MESH"})
    \\zigame.result({"ok": True, "vertices": len(obj.data.vertices), "quads": sum(1 for f in obj.data.polygons if len(f.vertices) == 4)})
;

/// The engine's own reading of a GLB: its bounds over every primitive.
const Bounds = struct { low: [3]f32, high: [3]f32 };

fn boundsOf(bytes: []const u8) !Bounds {
    var diag = gltf.Diag{};
    var model = try gltf.parse(allocator, bytes, null, &diag);
    defer model.deinit();
    var bounds: Bounds = .{ .low = @splat(std.math.inf(f32)), .high = @splat(-std.math.inf(f32)) };
    for (model.primitives) |primitive| {
        for (primitive.mesh.vertices) |vertex| {
            const position = [3]f32{ vertex.px, vertex.py, vertex.pz };
            for (0..3) |axis| {
                bounds.low[axis] = @min(bounds.low[axis], position[axis]);
                bounds.high[axis] = @max(bounds.high[axis], position[axis]);
            }
        }
    }
    return bounds;
}

fn near(expected: f32, actual: f32, within: f32) !void {
    if (@abs(expected - actual) <= within) return;
    std.debug.print("expected {d} within {d}, got {d}\n", .{ expected, within, actual });
    return error.TestExpectedApproxEqAbs;
}

test "tripo clean through a real Blender: a quad FBX in centimetres, standing aside, becomes a GLB in metres with its feet at the origin and its quads kept" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init(false);
    defer scratch.deinit();
    scratch.session.blender_host = .{ .synchronous_exports = true };

    var made = try scratch.ops().blenderRun(allocator, .{ .script = make_downloads, .file = "art/stand_ins.blend", .save = false, .background = true });
    defer made.deinit();
    if (!made.ok) std.debug.print("making the stand-ins: {s}\n{s}\n", .{ made.refused, made.stderr });
    try expect(made.ok);
    try scratch.downloaded("fig", "art/tripo/fig/fig.fbx");

    var cleaned = try scratch.ops().tripoClean(allocator, .{ .job = "fig" });
    defer cleaned.deinit();
    if (cleaned.refused.len > 0) std.debug.print("tripo_clean: {s}\n", .{cleaned.refused});
    try expectEqualStrings("", cleaned.refused);
    const stats = cleaned.clean.?;
    try expectEqualStrings("fbx", stats.source_format);
    try expectEqual(@as(u32, 96), stats.quads);
    try expectEqual(@as(u32, 1), stats.meshes);
    try near(1.7, stats.size[2], 0.001);
    // The file was in centimetres: Blender's importer scaled it by 0.01, and
    // the clean-up baked that into the mesh.
    try near(0.01, stats.unit_scale, 0.0001);

    // What the engine reads: Y up, 1.7 m tall from the floor, centred.
    const bytes = try scratch.session.project.readFile(allocator, "art/tripo/fig/clean/fig.glb", 64 << 20);
    defer allocator.free(bytes);
    const bounds = try boundsOf(bytes);
    try near(0, bounds.low[1], 0.001);
    try near(1.7, bounds.high[1], 0.001);
    try near(0, (bounds.low[0] + bounds.high[0]) / 2, 0.001);
    try near(0, (bounds.low[2] + bounds.high[2]) / 2, 0.001);
    try near(0.5, bounds.high[0] - bounds.low[0], 0.001);

    // The .blend beside it keeps the quads, for art_check_mesh.
    var checked = try scratch.ops().artCheck(allocator, .mesh, .{ .file = "art/tripo/fig/fig.blend" });
    defer checked.deinit();
    if (checked.refused.len > 0) std.debug.print("art_check_mesh: {s}\n", .{checked.refused});
    try expect(contains(checked.report_json, "\"quads\": 96"));

    // And it imports.
    var imported = try scratch.ops().tripoImport(allocator, .{ .job = "fig" });
    defer imported.deinit();
    try expectEqualStrings("", imported.refused);
    try expectEqualStrings("assets/models/tripo/fig.glb", imported.files[0]);
}

test "tripo clean through a real Blender welds a GLB split at its UV seams, and turns and sizes it when asked" {
    var found = (try realBlender()) orelse return error.SkipZigTest;
    defer found.deinit(allocator);
    if (std.mem.indexOf(u8, found.path, "zig-cache") != null) return error.SkipZigTest;
    var scratch: Scratch = undefined;
    try scratch.init(false);
    defer scratch.deinit();
    scratch.session.blender_host = .{ .synchronous_exports = true };

    var made = try scratch.ops().blenderRun(allocator, .{ .script = make_downloads, .file = "art/stand_ins.blend", .save = false, .background = true });
    defer made.deinit();
    try expect(made.ok);
    try scratch.downloaded("seams", "art/tripo/seams/seams.glb");

    var cleaned = try scratch.ops().tripoClean(allocator, .{ .job = "seams", .height = 0.85, .turn_degrees = 90 });
    defer cleaned.deinit();
    if (cleaned.refused.len > 0) std.debug.print("tripo_clean: {s}\n", .{cleaned.refused});
    try expectEqualStrings("", cleaned.refused);
    const stats = cleaned.clean.?;
    try expectEqualStrings("glb", stats.source_format);
    // 98 vertices in the box; the GLB had split them along its seams.
    try expect(stats.vertices_before > stats.vertices);
    try expectEqual(@as(u32, 98), stats.vertices);
    try expectEqual(stats.vertices_before - stats.vertices, stats.welded);

    // Half the height, and turned a quarter: its 0.5 m width now runs along
    // the engine's Z.
    const bytes = try scratch.session.project.readFile(allocator, "art/tripo/seams/clean/seams.glb", 64 << 20);
    defer allocator.free(bytes);
    const bounds = try boundsOf(bytes);
    try near(0, bounds.low[1], 0.001);
    try near(0.85, bounds.high[1], 0.001);
    try near(0.25, bounds.high[2] - bounds.low[2], 0.001);
    try near(0.15, bounds.high[0] - bounds.low[0], 0.001);
}
