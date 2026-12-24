//! `assets/import.zig`: classification, content validation, naming and the
//! dedupe walk.
const std = @import("std");
const import = @import("import.zig");
const fixtures = @import("fixtures.zig");
const project_mod = @import("../project/project.zig");
const open_files = @import("../harness/open_files.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;

test "classify reads the kind off the extension, case-insensitively" {
    try std.testing.expectEqual(import.Kind.texture, import.classify("crate.png").?);
    try std.testing.expectEqual(import.Kind.texture, import.classify("Crate.PNG").?);
    try std.testing.expectEqual(import.Kind.texture, import.classify("photo.jpg").?);
    try std.testing.expectEqual(import.Kind.model, import.classify("crate.glb").?);
    try std.testing.expectEqual(import.Kind.model, import.classify("crate.gltf").?);
    try std.testing.expectEqual(import.Kind.sound, import.classify("coin.wav").?);
    try std.testing.expectEqual(import.Kind.sound, import.classify("music.ogg").?);
    try std.testing.expectEqual(import.Kind.font, import.classify("Inter.ttf").?);
    try std.testing.expectEqual(import.Kind.font, import.classify("Inter.otf").?);
    try std.testing.expect(import.classify("notes.txt") == null);
    try std.testing.expect(import.classify("nothing") == null);
}

test "resolveKind: auto follows the extension, an explicit kind wins" {
    try std.testing.expectEqual(import.Kind.model, import.resolveKind(.auto, "x.glb").?);
    try std.testing.expect(import.resolveKind(.auto, "x.bin") == null);
    // An explicit kind is honoured even for an unknown extension: `inspect` is
    // what then decides whether the bytes are really that kind.
    try std.testing.expectEqual(import.Kind.texture, import.resolveKind(.texture, "x.bin").?);
}

test "each kind lands in its own directory" {
    try std.testing.expectEqualStrings("textures", import.Kind.texture.directory());
    try std.testing.expectEqualStrings("models", import.Kind.model.directory());
    try std.testing.expectEqualStrings("sounds", import.Kind.sound.directory());
    try std.testing.expectEqualStrings("fonts", import.Kind.font.directory());
}

/// The sample checkerboard every texture test imports.
fn checkerBytes() ![]u8 {
    return fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
}

test "inspect: a real PNG reports its size, a mislabelled one is refused" {
    const bytes = try checkerBytes();
    defer allocator.free(bytes);
    const info = try import.inspect(allocator, .texture, "checker.png", bytes);
    try std.testing.expectEqual(import.Kind.texture, info.kind);
    try std.testing.expect(info.width > 0 and info.height > 0);

    // The extension lies: the bytes are a PNG, the name says WAV.
    try std.testing.expectError(error.InvalidAsset, import.inspect(allocator, .sound, "checker.wav", bytes));
    // And the kind lies about the bytes.
    try std.testing.expectError(error.InvalidAsset, import.inspect(allocator, .texture, "broken.png", "not a png at all"));
}

test "inspect: a JPEG is measured like a PNG, under either extension, and a refusal says why" {
    const photo = jpegSeed("420-35x27.jpg");
    for ([_][]const u8{ "photo.jpg", "photo.JPEG", "named-wrong.png" }) |name| {
        const info = try import.inspect(allocator, .texture, name, photo);
        try std.testing.expectEqual(import.Format.jpeg, info.format);
        try std.testing.expectEqual(@as(u32, 35), info.width);
        try std.testing.expectEqual(@as(u32, 27), info.height);
    }
    var diag = import.Diag{};
    try std.testing.expectError(error.InvalidAsset, import.inspectDiag(allocator, .texture, "photo.jpg", "still not a jpeg", &diag));
    try std.testing.expectEqualStrings("not a PNG or JPEG file", diag.message());
    try std.testing.expectError(error.InvalidAsset, import.inspectDiag(allocator, .texture, "photo.jpg", photo[0 .. photo.len - 60], &diag));
    try std.testing.expectEqualStrings("a JPEG that is cut short: the file ends before the picture does", diag.message());
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "inspect: a WAV and an OGG are told apart by their header" {
    const wav = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt ";
    const info = try import.inspect(allocator, .sound, "coin.wav", wav);
    try std.testing.expectEqual(import.Kind.sound, info.kind);
    try std.testing.expectError(error.InvalidAsset, import.inspect(allocator, .sound, "coin.wav", "RIFFxxxxAVI "));

    const ogg = "OggS" ++ [_]u8{ 0, 2, 0, 0 };
    _ = try import.inspect(allocator, .sound, "music.ogg", ogg);
    try std.testing.expectError(error.InvalidAsset, import.inspect(allocator, .sound, "music.ogg", "Vorbis"));
}

test "inspect: font magic covers TrueType, collections and OTTO" {
    const truetype = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0, 0, 0, 0 };
    _ = try import.inspect(allocator, .font, "F.ttf", &truetype);
    _ = try import.inspect(allocator, .font, "F.otf", "OTTO____");
    _ = try import.inspect(allocator, .font, "F.ttc", "ttcf____");
    try std.testing.expectError(error.InvalidAsset, import.inspect(allocator, .font, "F.ttf", "%PDF-1.4"));
}

test "inspect: a GLB reports its primitives and bounds in metres" {
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    // A GLB carries its own buffer, so nothing is resolved against the path.
    const info = try import.inspect(allocator, .model, "cube.glb", glb);
    try std.testing.expectEqual(import.Kind.model, info.kind);
    try std.testing.expect(info.primitives >= 1);
    try std.testing.expect(info.triangles >= 12);
    // A 1 m cube is nowhere near the millimetre threshold.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), info.unit_scale, 1e-6);
    try std.testing.expect(info.largestExtent() > 0.5 and info.largestExtent() < 5.0);
}

test "inspectDiag: a model naming a file outside its folder is refused, and says which URI" {
    // docs/ASSETS.md -> "External files". The refusal happens before any
    // file is read, so the path the bytes claim to come from need not exist.
    const json =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"%2e%2e/%2e%2e/secret.bin"}]}
    ;
    const gltf = @import("gltf.zig");
    var diag = gltf.Diag{};
    try std.testing.expectError(error.InvalidAsset, import.inspectDiag(allocator, .model, "downloads/evil.gltf", json, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "buffers[0]: uri \"%2e%2e/%2e%2e/secret.bin\" climbs out") != null);
}

test "the unit ladder: metres, then centimetres, then millimetres" {
    // A prop, a character, a building: all plausible at metre scale.
    try std.testing.expectEqual(@as(f32, 1), import.unitScaleFor(0.5));
    try std.testing.expectEqual(@as(f32, 1), import.unitScaleFor(1.8));
    try std.testing.expectEqual(@as(f32, 1), import.unitScaleFor(60));

    // 140 units is the Khronos Fox: centimetres, and 1.4 m afterwards. Reading
    // it as millimetres would deliver a 14 cm fox — "scaled", visibly wrong.
    try std.testing.expectEqual(import.centimetre_scale, import.unitScaleFor(140));
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), 140 * import.unitScaleFor(140), 0.001);

    // 1 700 units is a 1.7 m character in millimetres.
    try std.testing.expectEqual(import.millimetre_scale, import.unitScaleFor(1700));
    try std.testing.expectApproxEqAbs(@as(f32, 1.7), 1700 * import.unitScaleFor(1700), 0.001);

    // Nothing non-finite ever becomes a scale.
    try std.testing.expectEqual(@as(f32, 1), import.unitScaleFor(std.math.nan(f32)));
    try std.testing.expectEqual(@as(f32, 1), import.unitScaleFor(std.math.inf(f32)));

    try std.testing.expectEqualStrings("metres", import.unitNameFor(1));
    try std.testing.expectEqualStrings("centimetres", import.unitNameFor(import.centimetre_scale));
    try std.testing.expectEqualStrings("millimetres", import.unitNameFor(import.millimetre_scale));
}

test "sanitizeStem keeps a good name, folds a bad one, never returns nothing" {
    var buffer: [import.max_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("crate", import.sanitizeStem(&buffer, "crate.glb"));
    try std.testing.expectEqualStrings("crate", import.sanitizeStem(&buffer, "/home/me/pics/crate.glb"));
    try std.testing.expectEqualStrings("my_crate", import.sanitizeStem(&buffer, "my  crate!!.png"));
    try std.testing.expectEqualStrings("a-b_c.d", import.sanitizeStem(&buffer, "a-b_c.d.png"));
    try std.testing.expectEqualStrings("asset", import.sanitizeStem(&buffer, "!!!.png"));
    // A dot-file has no extension as far as `std.fs.path` is concerned, so the
    // whole name is the stem; the leading dot comes off so the copy is not
    // hidden.
    try std.testing.expectEqualStrings("png", import.sanitizeStem(&buffer, ".png"));
}

test "lowerExtension and suggestedEntityName" {
    var ext_buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings(".png", import.lowerExtension(&ext_buffer, "Crate.PNG"));
    try std.testing.expectEqualStrings("", import.lowerExtension(&ext_buffer, "Crate"));

    var name_buffer: [import.max_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("Crate", import.suggestedEntityName(&name_buffer, "crate.glb"));
    try std.testing.expectEqualStrings("Coin_gold", import.suggestedEntityName(&name_buffer, "coin gold.wav"));
}

/// A throwaway project in a temp directory.
const TestProject = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,

    fn init() !TestProject {
        var host: TestProject = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .project = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(std.testing.io, &host.buffer);
        host.project = try project_mod.Project.createWithOptions(allocator, host.buffer[0..length], "empty", "ImportTest", .{ .git = false });
        return host;
    }

    fn deinit(self: *TestProject) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

test "place: the first copy lands in assets/<kind>/, identical bytes are never copied twice" {
    var host = try TestProject.init();
    defer host.deinit();

    const bytes = try checkerBytes();
    defer allocator.free(bytes);

    const first = try import.place(allocator, &host.project, .texture, "checker.png", bytes);
    defer allocator.free(first.path);
    try std.testing.expectEqualStrings("assets/textures/checker.png", first.path);
    try std.testing.expect(!first.deduplicated);
    try std.testing.expect(host.project.exists(first.path));

    // The same file again, under a different name: the existing path comes
    // back and nothing new is written.
    const again = try import.place(allocator, &host.project, .texture, "copy-of-checker.png", bytes);
    defer allocator.free(again.path);
    try std.testing.expectEqualStrings("assets/textures/checker.png", again.path);
    try std.testing.expect(again.deduplicated);
    try std.testing.expect(!host.project.exists("assets/textures/copy-of-checker.png"));
}

test "place: a file that the project has already, imported twenty times over, leaves no folder open" {
    var host = try TestProject.init();
    defer host.deinit();
    const bytes = try checkerBytes();
    defer allocator.free(bytes);
    const first = try import.place(allocator, &host.project, .texture, "checker.png", bytes);
    defer allocator.free(first.path);

    const Again = struct {
        project: *const project_mod.Project,
        bytes: []const u8,

        fn place(again: @This()) !void {
            const placed = try import.place(allocator, again.project, .texture, "checker.png", again.bytes);
            defer allocator.free(placed.path);
            try std.testing.expect(placed.deduplicated);
        }
    };
    try open_files.expectNoneKept(20, Again{ .project = &host.project, .bytes = bytes }, Again.place);
}

test "place: a file that a repository inside assets/ keeps in its .git is no copy of the asset" {
    var host = try TestProject.init();
    defer host.deinit();
    const bytes = try checkerBytes();
    defer allocator.free(bytes);
    // Git LFS keeps a large file as it is.
    try host.project.writeFile("assets/kit/.git/lfs/objects/ab/cd/abcd", bytes);

    const placed = try import.place(allocator, &host.project, .texture, "checker.png", bytes);
    defer allocator.free(placed.path);
    try std.testing.expectEqualStrings("assets/textures/checker.png", placed.path);
    try std.testing.expect(!placed.deduplicated);
}

test "place: a name taken by different bytes becomes _2" {
    var host = try TestProject.init();
    defer host.deinit();

    const first_bytes = try png.encodeRgba(allocator, 2, 2, &[_]u8{
        255, 0, 0,   255, 0,   255, 0,   255,
        0,   0, 255, 255, 255, 255, 255, 255,
    });
    defer allocator.free(first_bytes);
    const second_bytes = try png.encodeRgba(allocator, 2, 2, &[_]u8{
        0, 0, 0, 255, 0, 0, 0, 255,
        0, 0, 0, 255, 0, 0, 0, 255,
    });
    defer allocator.free(second_bytes);

    const first = try import.place(allocator, &host.project, .texture, "tile.png", first_bytes);
    defer allocator.free(first.path);
    try std.testing.expectEqualStrings("assets/textures/tile.png", first.path);

    const second = try import.place(allocator, &host.project, .texture, "tile.png", second_bytes);
    defer allocator.free(second.path);
    try std.testing.expectEqualStrings("assets/textures/tile_2.png", second.path);
    try std.testing.expect(!second.deduplicated);
    // Both are on disk: nothing was overwritten.
    try std.testing.expect(host.project.exists("assets/textures/tile.png"));
    try std.testing.expect(host.project.exists("assets/textures/tile_2.png"));
}

test "findIdentical sees a file the project already had, wherever it sits" {
    var host = try TestProject.init();
    defer host.deinit();

    const bytes = try checkerBytes();
    defer allocator.free(bytes);
    // Hand-placed, not imported: dedupe is by content, not by directory.
    try host.project.writeFile("assets/hand/placed.png", bytes);

    const found = (try import.findIdentical(allocator, &host.project, bytes)).?;
    defer allocator.free(found);
    try std.testing.expectEqualStrings("assets/hand/placed.png", found);

    try std.testing.expect(try import.findIdentical(allocator, &host.project, "different bytes entirely") == null);
}

// ─── A model's sidecar in its measurements (docs/ASSETS.md → "Import settings") ──

/// A box `2 * half` across, measured by `inspect` the way an import measures.
fn inspectBox(half: [3]f32) !import.Info {
    const glb = try fixtures.boxGlb(allocator, half);
    defer allocator.free(glb);
    return import.inspect(allocator, .model, "box.glb", glb);
}

test "withImport measures a model as its sidecar makes it" {
    // 140 units tall: the Khronos Fox's size, so the ladder reads centimetres.
    const fox = try inspectBox(.{ 20, 70, 20 });
    try std.testing.expectEqual(import.centimetre_scale, fox.unit_scale);
    try std.testing.expectApproxEqAbs(@as(f32, -70), fox.min[1], 1e-4);

    // No model keys: nothing changes.
    const same = fox.withImport(.{});
    try std.testing.expectEqual(fox.unit_scale, same.unit_scale);
    try std.testing.expectApproxEqAbs(fox.min[1], same.min[1], 1e-4);

    // A sidecar `scale` IS the unit decision: the bounds are what will be
    // drawn (1.4 m), and the ladder stands down rather than shrinking the
    // entity a second time.
    const scaled = fox.withImport(.{ .scale = 0.01 });
    try std.testing.expectApproxEqAbs(@as(f32, -0.7), scaled.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), scaled.largestExtent(), 1e-5);
    try std.testing.expectEqual(@as(f32, 1), scaled.unit_scale);
}

test "withImport turns a Z-up model's bounds the way the loader turns the model" {
    // A 1.6 m mast along the FILE's Z, centred on the origin.
    const mast = try inspectBox(.{ 0.1, 0.1, 0.8 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), mast.max[1], 1e-5);
    const upright = mast.withImport(.{ .z_up = true });
    // (x, y, z) -> (x, z, -y): the Z range became the Y range.
    try std.testing.expectApproxEqAbs(@as(f32, -0.8), upright.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), upright.max[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), upright.max[2], 1e-5);
    // A turn is not a unit: the ladder still runs on a turned file.
    try std.testing.expectEqual(@as(f32, 1), upright.unit_scale);
}

test "inspectInProject reads a model and its sidecar the way the renderer will" {
    var host = try TestProject.init();
    defer host.deinit();
    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    try host.project.writeFile("assets/models/cube.glb", glb);

    const plain = try import.inspectInProject(allocator, &host.project, "assets/models/cube.glb");
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), plain.max[1], 1e-5);

    try host.project.writeFile("assets/models/cube.glb.import.json", "{\"scale\": 2}\n");
    const doubled = try import.inspectInProject(allocator, &host.project, "assets/models/cube.glb");
    try std.testing.expectApproxEqAbs(@as(f32, 1), doubled.max[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), doubled.min[0], 1e-5);
}
