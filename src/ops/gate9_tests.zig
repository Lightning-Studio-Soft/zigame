//! **The Phase 9 gate, as a test.** (docs/ASSETS.md)
//!
//! The gate reads: *drop a PNG, a GLB and a WAV onto the preview; the sprite
//! appears where it was dropped, the model stands on the ground with its
//! texture and casts a shadow, `/assets` shows three files with one user each,
//! the project folder holds only plain files, and the agent's next
//! `list_entities` sees all three.* Everything in that sentence except the
//! **drop gesture and the sheet** — which are the editor's half — is the engine's,
//! and this file performs it end to end on a throwaway project through the
//! `import_asset`, `list_assets` and `history` ops.
//!
//! Written before the editor half exists on purpose: when the drop target and
//! the `/assets` sheet land they add a gesture on top of a scenario that
//! already passes, rather than being the first thing that ever ran it.
//!
//! Two halves, and only one of them needs a GPU:
//!
//! - the **scene** half (files copied, entities spawned, components written,
//!   the sidecar, the where-used counts, one `edit:` checkpoint per import,
//!   and the same scene bytes on three runs in one process) runs everywhere;
//! - the **pixel** half (the model's own pixels appear, and darker pixels
//!   appear where its shadow falls) skips with `SkipZigTest` on a machine with
//!   no adapter, like every other render test.
//!
//! The pixel half is deliberately geometry-free: it renders the scene with and
//! without the imported model and counts pixels that got brighter (the model
//! drew) and pixels that got darker (it cast a shadow onto something). That is
//! the gate's claim, and it survives a camera tweak, a template change or a new
//! default light.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const import_settings = @import("../assets/import_settings.zig");
const headless = @import("../gpu/headless.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The Khronos sample the animation tests already use, so the gate imports a
/// real-world glTF rather than one the engine wrote itself.
const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

/// Where the three files are dropped, in world metres.
const drop_point = [3]f32{ 1.5, 0, -2 };

/// A WAV header the importer validates (nothing decodes it here).
const wav_bytes = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt " ++ [_]u8{ 16, 0, 0, 0 };

/// A throwaway project **with git**, plus a scratch folder outside it holding
/// the files being dropped in — an import's source always lives elsewhere.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: *Session,

    fn init() !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "desktop" });
        errdefer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);

        // git on: the gate asserts one checkpoint per import, and a checkpoint
        // is a commit.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Gate", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .outside = outside, .session = session };
    }

    fn deinit(self: *Gate) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    /// Put `bytes` on the "desktop" and return the absolute path.
    fn onDesktop(self: *Gate, name: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.outside, name });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
        return path;
    }

    /// The open scene as it is on disk, so the assertions are about the FILE
    /// the person and the agent both read, not about memory.
    fn sceneBytes(self: *Gate) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 4 * 1024 * 1024);
    }
};

/// A 32x32 checkerboard: big enough to have a mip chain, small enough to be free.
fn checkerBytes() ![]u8 {
    return fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
}

/// The three imports the gate performs, in order. Returns the scene file's
/// bytes afterwards (the caller frees) so several runs can be compared.
fn runTheGate(gate: *Gate) ![]u8 {
    const texture = try checkerBytes();
    defer allocator.free(texture);
    const texture_source = try gate.onDesktop("tile.png", texture);
    defer allocator.free(texture_source);
    const model_source = try gate.onDesktop("fox.glb", fox_glb);
    defer allocator.free(model_source);
    const sound_source = try gate.onDesktop("coin.wav", wav_bytes);
    defer allocator.free(sound_source);

    // ── The PNG ──────────────────────────────────────────────────────────
    const picture = try gate.ops().importAsset(allocator, .{ .source_path = texture_source, .place = drop_point });
    defer Session.freeImportResult(allocator, picture);
    try expectEqualStrings("assets/textures/tile.png", picture.asset_path);
    try expectEqual(api.AssetKind.texture, picture.kind);
    try expect(!picture.deduplicated);
    // The sandbox is a 3D template (a perspective camera), so a picture becomes
    // a textured plane rather than a Sprite.
    const plane = picture.entity.?;
    const plane_renderer = gate.session.world.getComponent(plane, components.MeshRenderer).?;
    try expectEqualStrings("plane", plane_renderer.getMesh());
    try expectEqualStrings("assets/textures/tile.png", plane_renderer.getMaterial());

    // ── The GLB ──────────────────────────────────────────────────────────
    const model = try gate.ops().importAsset(allocator, .{ .source_path = model_source, .place = drop_point });
    defer Session.freeImportResult(allocator, model);
    try expectEqualStrings("assets/models/fox.glb", model.asset_path);
    try expectEqual(api.AssetKind.model, model.kind);
    const fox = model.entity.?;
    try expectEqualStrings("Fox", model.entity_name);
    const fox_renderer = gate.session.world.getComponent(fox, components.MeshRenderer).?;
    try expectEqualStrings("assets/models/fox.glb", fox_renderer.getMesh());
    const fox_transform = gate.session.world.getComponent(fox, components.Transform).?;
    try expectEqual(@as(f32, drop_point[0]), fox_transform.position[0]);
    try expectEqual(@as(f32, drop_point[2]), fox_transform.position[2]);
    // The Fox is authored in centimetres (its bounds are ~140 across), so the
    // importer writes `scale: 0.01` into the FILE's sidecar — every use of
    // it is metres, not only this entity (docs/GAME_QUALITY.md, the
    // baseline's fox) — and the entity stays at scale 1. Whatever it decides,
    // the model must STAND on the drop point, not sink through it.
    try expect(model.warnings.len >= 1);
    try expectEqual(@as(f32, 0.01), import_settings.read(allocator, &gate.session.project, model.asset_path).scale);
    try expectEqual(@as(f32, 1), fox_transform.scale[1]);
    try expect(model.size.?[1] > 0.3 and model.size.?[1] < 2);
    try expect(fox_transform.position[1] >= drop_point[1] - 0.001);

    // ── The WAV ──────────────────────────────────────────────────────────
    const sound = try gate.ops().importAsset(allocator, .{ .source_path = sound_source, .place = drop_point });
    defer Session.freeImportResult(allocator, sound);
    try expectEqualStrings("assets/sounds/coin.wav", sound.asset_path);
    try expectEqual(api.AssetKind.sound, sound.kind);
    const speaker = sound.entity.?;
    const source = gate.session.world.getComponent(speaker, components.AudioSource).?;
    try expectEqualStrings("assets/sounds/coin.wav", source.getClip());

    // ── The same bytes twice ─────────────────────────────────────────────
    const again_source = try gate.onDesktop("tile-copy.png", texture);
    defer allocator.free(again_source);
    const again = try gate.ops().importAsset(allocator, .{ .source_path = again_source });
    defer Session.freeImportResult(allocator, again);
    try expect(again.deduplicated);
    try expectEqualStrings(picture.asset_path, again.asset_path);
    try expect(!gate.session.project.exists("assets/textures/tile-copy.png"));

    // ── Sidecars: written only when a default changes ────────────────────
    // No sheet was detected and nothing else differs from the engine's
    // defaults, so the picture and the sound have none; the model has the one
    // its units decided.
    try expect(!gate.session.project.exists("assets/textures/tile.png.import.json"));
    try expect(gate.session.project.exists("assets/models/fox.glb.import.json"));
    try expect(!gate.session.project.exists("assets/sounds/coin.wav.import.json"));

    // ...and one that DOES change a default writes exactly the key that changed.
    try import_settings.write(allocator, &gate.session.project, picture.asset_path, .{ .filter = .nearest });
    const sidecar = try gate.session.project.readFile(allocator, "assets/textures/tile.png.import.json", 4096);
    defer allocator.free(sidecar);
    try expect(std.mem.indexOf(u8, sidecar, "nearest") != null);
    try expect(std.mem.indexOf(u8, sidecar, "mipmaps") == null);
    // Setting it back to the defaults removes the file rather than leaving one
    // that says nothing.
    try import_settings.write(allocator, &gate.session.project, picture.asset_path, .{});
    try expect(!gate.session.project.exists("assets/textures/tile.png.import.json"));

    // ── `/assets`: three files, one user each ────────────────────────────
    // The scene has to be on disk for the where-used scan to see it; the last
    // import's checkpoint already saved it.
    const listed = try gate.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, listed);
    var imported: u32 = 0;
    for (listed) |summary| {
        const is_ours = std.mem.eql(u8, summary.path, picture.asset_path) or
            std.mem.eql(u8, summary.path, model.asset_path) or
            std.mem.eql(u8, summary.path, sound.asset_path);
        if (!is_ours) continue;
        imported += 1;
        if (summary.used_by != 1) {
            std.debug.print("{s}: used by {d}, expected 1\n", .{ summary.path, summary.used_by });
            return error.WrongUserCount;
        }
        try expect(summary.bytes > 0);
    }
    try expectEqual(@as(u32, 3), imported);

    // ── The agent's next `list_entities` sees all three ──────────────────
    const entities = try gate.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, entities);
    var seen_plane = false;
    var seen_fox = false;
    var seen_speaker = false;
    for (entities) |summary| {
        if (summary.id == plane) seen_plane = true;
        if (summary.id == fox) seen_fox = true;
        if (summary.id == speaker) seen_speaker = true;
    }
    try expect(seen_plane and seen_fox and seen_speaker);

    // ── One `edit:` checkpoint per import ────────────────────────────────
    const log = try gate.ops().history(allocator, .{});
    defer log.deinit();
    var direct_edits: u32 = 0;
    for (log.checkpoints) |checkpoint| {
        if (checkpoint.kind != .direct_edit) continue;
        if (!std.mem.startsWith(u8, checkpoint.caption, "Imported ")) continue;
        direct_edits += 1;
    }
    // Four calls, but the fourth imported nothing new, so it had nothing to
    // commit: three checkpoints, one per file that actually arrived.
    try expectEqual(@as(u32, 3), direct_edits);

    return gate.sceneBytes();
}

test "the Phase 9 gate: a PNG, a GLB and a WAV land in the project, in the scene and in the history" {
    var gate = try Gate.init();
    defer gate.deinit();
    const scene = try runTheGate(&gate);
    defer allocator.free(scene);

    // The project folder holds only plain files — the scene the assertions were
    // about is readable JSON naming every asset by its project-relative path.
    try expect(std.mem.indexOf(u8, scene, "assets/models/fox.glb") != null);
    try expect(std.mem.indexOf(u8, scene, "assets/textures/tile.png") != null);
    try expect(std.mem.indexOf(u8, scene, "assets/sounds/coin.wav") != null);
}

test "the gate is deterministic: three runs in one process write the same scene" {
    var previous: ?[]u8 = null;
    defer if (previous) |bytes| allocator.free(bytes);
    for (0..3) |run| {
        var gate = try Gate.init();
        defer gate.deinit();
        const scene = try runTheGate(&gate);
        if (previous) |earlier| {
            if (!std.mem.eql(u8, earlier, scene)) {
                std.debug.print("run {d} wrote a different scene than the one before it\n", .{run});
                allocator.free(scene);
                return error.SceneNotDeterministic;
            }
            allocator.free(scene);
        } else {
            previous = scene;
        }
    }
}

test "the Phase 9 gate, in pixels: the model draws and it casts a shadow" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;

    var gate = try Gate.init();
    defer gate.deinit();
    var renderer = headless.SessionRenderer.initOn(allocator, device, gate.root) catch |err| {
        std.debug.print("no headless session renderer ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer renderer.deinit();
    gate.session.setRenderer(renderer.renderer());

    // Four pictures, so the model and its shadow are each measured by what only
    // they change — not by "the model is brighter than what it covers", which
    // held on the old dark backdrop and broke the day the sandbox gained a noon
    // sky and a steeper sun (Phase 12: 5 brighter, 543 darker, for a fox that
    // drew and shadowed perfectly well).
    const before_lit = try renderScene(&gate, "before.png");
    defer allocator.free(before_lit);
    setSunShadows(&gate, false);
    const before_flat = try renderScene(&gate, "before-flat.png");
    defer allocator.free(before_flat);
    setSunShadows(&gate, true);

    const model_source = try gate.onDesktop("fox.glb", fox_glb);
    defer allocator.free(model_source);
    const model = try gate.ops().importAsset(allocator, .{ .source_path = model_source, .place = drop_point });
    defer Session.freeImportResult(allocator, model);

    const after_lit = try renderScene(&gate, "after.png");
    defer allocator.free(after_lit);
    setSunShadows(&gate, false);
    const after_flat = try renderScene(&gate, "after-flat.png");
    defer allocator.free(after_flat);
    setSunShadows(&gate, true);
    try expectEqual(before_lit.len, after_lit.len);

    // The model: what changes between the two SHADOWLESS pictures — the fox
    // itself and nothing else. Its shadow: what the sun's shadows darken after
    // the import that they did not darken before it. Both counted over the
    // whole frame, so nothing depends on where the camera happens to be.
    var drawn: u32 = 0;
    var shadowed: u32 = 0;
    var index: usize = 0;
    while (index < before_lit.len) : (index += 4) {
        const flat_was = luma(before_flat[index .. index + 3]);
        const flat_now = luma(after_flat[index .. index + 3]);
        if (@abs(flat_now - flat_was) > 12) drawn += 1;
        const shadow_was = luma(before_lit[index .. index + 3]) + 12 < flat_was;
        const shadow_now = luma(after_lit[index .. index + 3]) + 12 < flat_now;
        if (shadow_now and !shadow_was) shadowed += 1;
    }
    std.debug.print("gate pixels: {d} drawn (the model), {d} newly shadowed (its shadow)\n", .{ drawn, shadowed });
    // The bound is deliberately far below the measured counts — the claim is
    // "it drew and it cast a shadow", not "it covered exactly this many
    // pixels", and a camera tweak or a template change must not turn the gate
    // red for the wrong reason.
    try expect(drawn > 50);
    try expect(shadowed > 50);
}

/// Turn every directional light's shadows on or off, straight in the world
/// the next screenshot draws (the measurement's own switch, not an edit).
fn setSunShadows(gate: *Gate, on: bool) void {
    for (gate.session.world.entitiesWith(components.LightComponent)) |entity| {
        const light = gate.session.world.getComponentMut(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional) light.cast_shadows = on;
    }
}

/// Render the open scene through the session's own screenshot op and read the
/// PNG back — the same path `zigame screenshot` and the agent's tool take.
fn renderScene(gate: *Gate, name: []const u8) ![]u8 {
    const relative = try std.fmt.allocPrint(allocator, ".zigame/{s}", .{name});
    defer allocator.free(relative);
    try gate.ops().screenshot(.{ .path = relative, .width = 640, .height = 400 });
    const bytes = try gate.session.project.readFile(allocator, relative, 32 * 1024 * 1024);
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    errdefer image.deinit(allocator);
    const pixels = try allocator.dupe(u8, image.rgba);
    image.deinit(allocator);
    return pixels;
}

fn luma(rgb: []const u8) f32 {
    return 0.2126 * @as(f32, @floatFromInt(rgb[0])) +
        0.7152 * @as(f32, @floatFromInt(rgb[1])) +
        0.0722 * @as(f32, @floatFromInt(rgb[2]));
}
