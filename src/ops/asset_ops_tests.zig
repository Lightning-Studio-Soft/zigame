//! The three asset ops end to end on a real project: `import_asset` copies,
//! validates, spawns and checkpoints; `list_assets` counts users;
//! `remove_asset` refuses to delete something a scene still names.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const import_settings = @import("../assets/import_settings.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project session plus a scratch directory OUTSIDE it holding the files the
/// tests import — the whole point of an import is that the source lives
/// somewhere else.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads" });
        errdefer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .outside = outside, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Write `bytes` into the scratch directory and return its absolute path.
    fn drop(self: *Fixture, name: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.outside, name });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
        return path;
    }

    /// Write `bytes` at `parts` under the scratch directory, making folders.
    fn dropUnder(self: *Fixture, parts: []const []const u8, bytes: []const u8) !void {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(allocator);
        try all.append(allocator, self.outside);
        try all.appendSlice(allocator, parts);
        const path = try std.fs.path.join(allocator, all.items);
        defer allocator.free(path);
        const io = blocking_io.io();
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }
};

fn checkerBytes() ![]u8 {
    return fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
}

/// A WAV header the importer accepts (nothing decodes it in these tests).
const wav_bytes = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt ";

test "import_asset copies a model in and stands it on the drop point" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();

    const glb = try fixtures.cubeGlb(allocator);
    defer allocator.free(glb);
    const source = try fixture.drop("crate.glb", glb);
    defer allocator.free(source);

    const result = try fixture.ops().importAsset(allocator, .{
        .source_path = source,
        .place = .{ 2, 0, -3 },
        .checkpoint = false,
    });
    defer Session.freeImportResult(allocator, result);

    try expectEqualStrings("assets/models/crate.glb", result.asset_path);
    try expectEqual(api.AssetKind.model, result.kind);
    try expect(!result.deduplicated);
    try expect(fixture.session.project.exists(result.asset_path));

    const entity = result.entity.?;
    try expectEqualStrings("Crate", result.entity_name);
    const renderer = fixture.session.world.getComponent(entity, components.MeshRenderer).?;
    try expectEqualStrings("assets/models/crate.glb", renderer.getMesh());
    const transform = fixture.session.world.getComponent(entity, components.Transform).?;
    try expectEqual(@as(f32, 2), transform.position[0]);
    try expectEqual(@as(f32, -3), transform.position[2]);
    // The cube is centred on its own origin, so standing it on y = 0 lifts it
    // by half its height rather than leaving it half buried.
    try expect(transform.position[1] > 0.1);
}

test "import_asset reads the same file twice without copying it twice" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);
    const first_source = try fixture.drop("checker.png", png_bytes);
    defer allocator.free(first_source);
    const second_source = try fixture.drop("checker-again.png", png_bytes);
    defer allocator.free(second_source);

    const first = try fixture.ops().importAsset(allocator, .{ .source_path = first_source, .checkpoint = false });
    defer Session.freeImportResult(allocator, first);
    const second = try fixture.ops().importAsset(allocator, .{ .source_path = second_source, .checkpoint = false });
    defer Session.freeImportResult(allocator, second);

    try expectEqualStrings(first.asset_path, second.asset_path);
    try expect(!first.deduplicated);
    try expect(second.deduplicated);
    try expect(!fixture.session.project.exists("assets/textures/checker-again.png"));
}

test "import_asset onto an entity paints it instead of spawning" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();

    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);
    const source = try fixture.drop("crate.png", png_bytes);
    defer allocator.free(source);

    const target = try fixture.ops().spawn(.{ .name = "Wall", .components_json = "{}" });
    const before = fixture.session.world.entityCount();
    const result = try fixture.ops().importAsset(allocator, .{
        .source_path = source,
        .target = target,
        .checkpoint = false,
    });
    defer Session.freeImportResult(allocator, result);

    try expectEqual(target, result.entity.?);
    try expectEqual(before, fixture.session.world.entityCount());
    const material = fixture.session.world.getComponent(target, components.MaterialComponent).?;
    try expectEqualStrings("assets/textures/crate.png", material.getBaseColorTexture());
}

test "import_asset makes a Sprite under an orthographic camera and a plane under a perspective one" {
    var flat = try Fixture.init("top_down_2d");
    defer flat.deinit();
    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);

    const flat_source = try flat.drop("hero.png", png_bytes);
    defer allocator.free(flat_source);
    const flat_result = try flat.ops().importAsset(allocator, .{ .source_path = flat_source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, flat_result);
    try expect(flat.session.world.getComponent(flat_result.entity.?, components.Sprite) != null);
    // The top-down template's camera looks straight DOWN, and a Sprite lies in
    // its entity's local XY plane — so an unrotated one is edge-on and draws
    // nothing. It wears the camera's rotation.
    const sprite_transform = flat.session.world.getComponent(flat_result.entity.?, components.Transform).?;
    const camera = flat.session.findEntityByName("Camera").?;
    const camera_transform = flat.session.world.getComponent(camera, components.Transform).?;
    inline for (0..4) |lane| {
        try std.testing.expectApproxEqAbs(camera_transform.rotation[lane], sprite_transform.rotation[lane], 0.0001);
    }

    var deep = try Fixture.init("sandbox3d");
    defer deep.deinit();
    const deep_source = try deep.drop("hero.png", png_bytes);
    defer allocator.free(deep_source);
    const deep_result = try deep.ops().importAsset(allocator, .{ .source_path = deep_source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, deep_result);
    const renderer = deep.session.world.getComponent(deep_result.entity.?, components.MeshRenderer).?;
    try expectEqualStrings("plane", renderer.getMesh());
    // A drop point is a surface: the picture sits just above it rather than
    // z-fighting with the thing it was dropped onto.
    const placed = deep.session.world.getComponent(deep_result.entity.?, components.Transform).?;
    try expect(placed.position[1] > 0 and placed.position[1] < 0.01);
    try expectEqualStrings("assets/textures/hero.png", renderer.getMaterial());
}

test "import_asset makes an AudioSource and, with no place and no target, only a file" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const source = try fixture.drop("coin.wav", wav_bytes);
    defer allocator.free(source);

    const quiet = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, quiet);
    try expect(quiet.entity == null);
    try expectEqualStrings("assets/sounds/coin.wav", quiet.asset_path);

    const placed = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 1, 2, 3 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, placed);
    const clip = fixture.session.world.getComponent(placed.entity.?, components.AudioSource).?;
    try expectEqualStrings("assets/sounds/coin.wav", clip.getClip());
}

test "import_asset registers a font in project.json and spawns nothing" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const zeros: [32]u8 = @splat(0);
    const ttf = [_]u8{ 0x00, 0x01, 0x00, 0x00 } ++ zeros;
    const source = try fixture.drop("Pixel.ttf", &ttf);
    defer allocator.free(source);

    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqual(api.AssetKind.font, result.kind);
    try expect(result.entity == null);
    try expectEqualStrings("assets/fonts/Pixel.ttf", result.asset_path);
    try expectEqualStrings("assets/fonts/Pixel.ttf", fixture.session.project.manifest().fontPath("Pixel").?);
}

test "importing a second font frees nothing the first one's faces still read, through either door" {
    // The HUD's font registry is process state, and dvui caches a face by the
    // POINTER to its bytes and reads them lazily while it rasterises glyphs
    // (project/fonts.zig). Both import doors refilled the registry with
    // `loadProject`, which frees every face first: the second font imported
    // into an open editor freed the bytes a live overlay was drawing with.
    const fonts = @import("../project/fonts.zig");
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    defer fonts.reset();
    // Three different files (the kit door keeps nothing twice by content).
    const zeros: [32]u8 = @splat(0);
    const pixel = [_]u8{ 0x00, 0x01, 0x00, 0x00, 1 } ++ zeros;
    const round = [_]u8{ 0x00, 0x01, 0x00, 0x00, 2 } ++ zeros;
    const chunky = [_]u8{ 0x00, 0x01, 0x00, 0x00, 3 } ++ zeros;

    const first = try fixture.drop("Pixel.ttf", &pixel);
    defer allocator.free(first);
    const one = try fixture.ops().importAsset(allocator, .{ .source_path = first, .checkpoint = false });
    defer Session.freeImportResult(allocator, one);
    try expect(fonts.get("Pixel") != null);
    const resets = fonts.resetCount();

    const second = try fixture.drop("Round.ttf", &round);
    defer allocator.free(second);
    const two = try fixture.ops().importAsset(allocator, .{ .source_path = second, .checkpoint = false });
    defer Session.freeImportResult(allocator, two);
    try expect(fonts.get("Round") != null);
    try expectEqual(resets, fonts.resetCount());

    const third = try fixture.drop("Chunky.ttf", &chunky);
    defer allocator.free(third);
    var kit = try fixture.ops().importAssets(allocator, .{ .sources = &.{third} });
    defer kit.deinit();
    try expect(fonts.get("Chunky") != null);
    try expectEqual(resets, fonts.resetCount());
    try expect(fonts.get("Pixel") != null);
}

test "import_asset brings a JPEG in like a PNG: copied, worn by a new entity, and check is clean" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const source = try fixture.drop("photo.jpg", jpegSeed("420-35x27.jpg"));
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqual(api.AssetKind.texture, result.kind);
    try expectEqualStrings("assets/textures/photo.jpg", result.asset_path);
    try expect(result.entity != null);
    try expect(fixture.session.project.exists("assets/textures/photo.jpg"));
    const checked = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, checked);
    for (checked.diagnostics) |diagnostic| {
        std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "photo") == null) catch |err| {
            std.debug.print("{s}\n", .{diagnostic.message});
            return err;
        };
    }
}

test "a model that uses an extension the engine leaves out is imported with a warning; one that requires it is refused" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const uses = try fixture.drop("uses.gltf", "{\"asset\":{\"version\":\"2.0\"},\"extensionsUsed\":[\"KHR_materials_dispersion\"]}");
    defer allocator.free(uses);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = uses, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    for (result.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "KHR_materials_dispersion") != null) break;
    } else return error.NothingSaid;

    const requires = try fixture.drop("requires.gltf", "{\"asset\":{\"version\":\"2.0\"},\"extensionsRequired\":[\"KHR_node_hover\"]}");
    defer allocator.free(requires);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = requires, .checkpoint = false }));
    try expect(!fixture.session.project.exists("assets/models/requires.gltf"));
}

test "a photo whose EXIF asks for a turn is imported as stored, and the import says so" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const photo = jpegSeed("420-35x27.jpg");
    // An APP1 right after the start marker: one tag, orientation 6.
    const turned = try std.mem.concat(allocator, u8, &.{
        photo[0..2],
        "\xff\xe1\x00\x22Exif\x00\x00II*\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00",
        photo[2..],
    });
    defer allocator.free(turned);
    const source = try fixture.drop("phone.jpg", turned);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    for (result.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "EXIF") != null) break;
    } else return error.NothingSaid;
}

test "a picture longer than a texture may be is imported, and the import says what is drawn" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const rgba = try allocator.alloc(u8, 16_384 * 4 * 4);
    defer allocator.free(rgba);
    @memset(rgba, 90);
    const wide = try @import("../image/png.zig").encodeRgba(allocator, 16_384, 4, rgba);
    defer allocator.free(wide);
    const source = try fixture.drop("wide.png", wide);
    defer allocator.free(source);
    const says = "16384x4 pixels are more than a texture holds (8192 on a side), so it is drawn from a copy of 8192x2";
    const alone = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, alone);
    for (alone.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, says) != null) break;
    } else return error.NothingSaid;
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "import_asset refuses a file that is not what its name claims, and one it cannot decode" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const liar = try fixture.drop("not-really.png", "this is a text file");
    defer allocator.free(liar);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = liar, .checkpoint = false }));

    const jpeg_bytes = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0 } ++ "JFIF".*;
    const jpeg = try fixture.drop("photo.jpg", &jpeg_bytes);
    defer allocator.free(jpeg);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = jpeg, .checkpoint = false }));

    const unknown = try fixture.drop("notes.txt", "hello");
    defer allocator.free(unknown);
    try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = unknown, .checkpoint = false }));

    try std.testing.expectError(error.NotFound, fixture.ops().importAsset(allocator, .{
        .source_path = "definitely/not/here.png",
        .checkpoint = false,
    }));
    // Nothing was copied by any of those.
    const list = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, list);
    for (list) |summary| try expect(std.mem.indexOf(u8, summary.path, "not-really") == null);
}

/// A one-triangle `.gltf`: its buffer at `buffer_uri`, and an image at
/// `image_uri` when there is one — both JSON-escaped.
fn gltfNaming(buffer_uri: []const u8, image_uri: ?[]const u8) ![]u8 {
    var images: std.Io.Writer.Allocating = .init(allocator);
    defer images.deinit();
    if (image_uri) |uri| try images.writer.print(",\"images\":[{{\"uri\":{f}}}]", .{std.json.fmt(uri, .{})});
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":36,"uri":{f}}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":36}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}],
        \\"nodes":[{{"mesh":0}}]{s}}}
    , .{ std.json.fmt(buffer_uri, .{}), images.written() });
}

fn triangleBuffer() [36]u8 {
    var bin: [36]u8 = undefined;
    for ([9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    return bin;
}

test "asset add refuses a .gltf whose external files leave its folder, and copies nothing" {
    // docs/ASSETS.md -> "External files". The file the model must never
    // reach sits next to the downloads folder, a perfectly good buffer.
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const bin = triangleBuffer();
    const secret = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(fixture.outside).?, "secret.bin" });
    defer allocator.free(secret);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = secret, .data = &bin });
    const forward_secret = try allocator.dupe(u8, secret);
    defer allocator.free(forward_secret);
    std.mem.replaceScalar(u8, forward_secret, '\\', '/');
    const file_uri = try std.fmt.allocPrint(allocator, "file:///{s}", .{std.mem.trimStart(u8, forward_secret, "/")});
    defer allocator.free(file_uri);

    const escaping = [_][]const u8{
        "../secret.bin",
        "%2e%2e/secret.bin",
        "%2E%2E%2Fsecret.bin",
        "..%5csecret.bin",
        "..\\secret.bin",
        "models/../../secret.bin",
        secret,
        file_uri,
        "tri.bin%00",
    };
    for (escaping) |uri| {
        const json = try gltfNaming(uri, null);
        defer allocator.free(json);
        const source = try fixture.drop("evil.gltf", json);
        defer allocator.free(source);
        if (fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false })) |result| {
            Session.freeImportResult(allocator, result);
            std.debug.print("\nasset add accepted a model whose buffer is \"{f}\"\n", .{std.zig.fmtString(uri)});
            return error.TestExpectedError;
        } else |err| try expectEqual(error.InvalidField, err);
        // An image is held to the same rule as a buffer.
        try fixture.dropUnder(&.{"tri.bin"}, &bin);
        const with_image = try gltfNaming("tri.bin", uri);
        defer allocator.free(with_image);
        const image_source = try fixture.drop("evil-image.gltf", with_image);
        defer allocator.free(image_source);
        try std.testing.expectError(error.InvalidField, fixture.ops().importAsset(allocator, .{ .source_path = image_source, .checkpoint = false }));
    }
    // Nothing reached the project: not the models, not the secret.
    const list = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, list);
    for (list) |summary| {
        try expect(std.mem.indexOf(u8, summary.path, "evil") == null);
        try expect(std.mem.indexOf(u8, summary.path, "secret") == null);
    }
}

test "asset add still brings a model's files from folders beside it, decoding each name once" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const bin = triangleBuffer();
    const wood = try checkerBytes();
    defer allocator.free(wood);
    // `%2e%2e` is a folder's literal name here: the URI `%252e%252e/...`
    // decodes ONCE to it. Decoding it a second time (the importer used to)
    // reaches the parent, where a different file waits.
    try fixture.dropUnder(&.{ "textures", "wood.png" }, wood);
    try fixture.dropUnder(&.{ "%2e%2e", "tri.bin" }, &bin);
    const parent_file = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(fixture.outside).?, "tri.bin" });
    defer allocator.free(parent_file);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = parent_file, .data = "the parent's file, which no import may copy" });
    const json = try gltfNaming("%252e%252e/tri.bin", "textures/wood.png");
    defer allocator.free(json);
    const source = try fixture.drop("crate.gltf", json);
    defer allocator.free(source);

    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expectEqualStrings("assets/models/crate.gltf", result.asset_path);
    const project = &fixture.session.project;
    try expect(project.exists("assets/models/textures/wood.png"));
    const copied = try project.readFile(allocator, "assets/models/%2e%2e/tri.bin", 1024);
    defer allocator.free(copied);
    try expectEqualStrings(&bin, copied);
    for (result.warnings) |line| try expect(std.mem.indexOf(u8, line, "missing") == null);
}

test "importing a sprite sheet writes the sidecar that says so" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();

    // Four opaque cells separated by transparent gutters.
    const width: u32 = 4 * 8 + 5;
    const height: u32 = 8 + 2;
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (0..4) |cell| {
        for (0..8) |row| {
            for (0..8) |column| {
                const index = ((row + 1) * width + (1 + cell * 9 + column)) * 4;
                pixels[index + 3] = 255;
            }
        }
    }
    const sheet = try @import("../image/png.zig").encodeRgba(allocator, width, height, pixels);
    defer allocator.free(sheet);
    const source = try fixture.drop("run.png", sheet);
    defer allocator.free(source);

    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    try expect(result.warnings.len >= 1);

    const settings = import_settings.read(allocator, &fixture.session.project, result.asset_path);
    try expectEqual(@as(u32, 4), settings.sprite_sheet.grid.columns);
    try expectEqual(@as(u32, 1), settings.sprite_sheet.grid.rows);
    try expect(!settings.mipmaps);

    const sprite = fixture.session.world.getComponent(result.entity.?, components.Sprite).?;
    try expectEqual(@as(f32, 4), sprite.frames[0]);
}

test "list_assets reports kind, size and the number of users" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);
    const source = try fixture.drop("tile.png", png_bytes);
    defer allocator.free(source);

    const imported = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, imported);

    {
        const list = try fixture.ops().listAssets(allocator);
        defer Session.freeAssetSummaries(allocator, list);
        var seen = false;
        for (list) |summary| {
            if (!std.mem.eql(u8, summary.path, imported.asset_path)) continue;
            seen = true;
            try expectEqual(api.AssetKind.texture, summary.kind);
            try expectEqual(@as(u64, png_bytes.len), summary.bytes);
            try expectEqual(@as(u32, 0), summary.used_by);
        }
        try expect(seen);
    }

    // Put it in the scene and save: now something uses it.
    const wall = try fixture.ops().spawn(.{ .name = "Wall", .components_json = "{\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"assets/textures/tile.png\"}}" });
    _ = wall;
    try fixture.ops().saveScene("scenes/main.json");
    {
        const list = try fixture.ops().listAssets(allocator);
        defer Session.freeAssetSummaries(allocator, list);
        for (list) |summary| {
            if (!std.mem.eql(u8, summary.path, imported.asset_path)) continue;
            try expectEqual(@as(u32, 1), summary.used_by);
        }
    }
}

test "remove_asset refuses a used file and takes the sidecar with it when forced" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);
    const source = try fixture.drop("tile.png", png_bytes);
    defer allocator.free(source);
    const imported = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, imported);
    try import_settings.write(allocator, &fixture.session.project, imported.asset_path, .{ .mipmaps = false });

    _ = try fixture.ops().spawn(.{ .name = "Wall", .components_json = "{\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"assets/textures/tile.png\"}}" });
    try fixture.ops().saveScene("scenes/main.json");

    try std.testing.expectError(error.InvalidField, fixture.ops().removeAsset(.{ .path = imported.asset_path }));
    try expect(fixture.session.project.exists(imported.asset_path));

    try fixture.ops().removeAsset(.{ .path = imported.asset_path, .force = true });
    try expect(!fixture.session.project.exists(imported.asset_path));
    try expect(!fixture.session.project.exists("assets/textures/tile.png.import.json"));

    try std.testing.expectError(error.NotFound, fixture.ops().removeAsset(.{ .path = "assets/textures/nothing.png" }));
}

test "asset rm takes a character's body, poses and borrowed clips with its model, but not a body another falls with" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    const own = [_][]const u8{ "assets/hero.glb.body.json", "assets/hero.glb.poses.json", "assets/hero.glb.clips.json" };
    for ([_]bool{ false, true }) |shared| {
        try project.writeFile("assets/hero.glb", "glTF");
        for (own) |file| try project.writeFile(file, "{}");
        if (shared) _ = try fixture.ops().spawn(.{ .name = "Twin", .components_json = "{\"Ragdoll\":{\"body\":\"assets/hero.glb.body.json\"}}" });
        try fixture.ops().removeAsset(.{ .path = "assets/hero.glb" });
        try expect(!project.exists("assets/hero.glb"));
        try expectEqual(shared, project.exists(own[0]));
        for (own[1..]) |file| try expect(!project.exists(file));
    }
}

test "list_assets names a material file as a material, and an unknown file as other" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    try fixture.session.project.writeFile("assets/materials/wood.json", "{}");
    try fixture.session.project.writeFile("assets/notes.txt", "not an asset at all");

    const list = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, list);
    var saw_material = false;
    var saw_other = false;
    for (list) |summary| {
        if (std.mem.eql(u8, summary.path, "assets/materials/wood.json")) {
            saw_material = true;
            // Authored, not imported: `classify` does not know it, and calling
            // it "other" would put the starter palette in the delete-unused pile
            // under the wrong label.
            try expectEqual(api.AssetKind.material, summary.kind);
        }
        if (std.mem.eql(u8, summary.path, "assets/notes.txt")) {
            saw_other = true;
            try expectEqual(api.AssetKind.other, summary.kind);
        }
    }
    try expect(saw_material and saw_other);
}

test "remove_asset refuses a file that a script names beside another text, in every way to write it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    for (@import("../assets/usage_tests.zig").beside_other_texts) |line| {
        errdefer std.debug.print("of {s}\n", .{line});
        try fixture.session.project.writeFile("assets/a.png", "a");
        try fixture.session.project.writeFile("scripts/a.lua", line);
        const list = try fixture.ops().listAssets(allocator);
        defer Session.freeAssetSummaries(allocator, list);
        try expectEqual(1, list.len);
        try expectEqual(1, list[0].used_by);
        try std.testing.expectError(error.InvalidField, fixture.ops().removeAsset(.{ .path = "assets/a.png" }));
        try expect(fixture.session.project.exists("assets/a.png"));
    }
}

test "one line that puts names together keeps no picture from being told as what it is" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    try project.writeFile("assets/a.png", "a");
    try project.writeFile("assets/b.png", "b");
    try project.writeFile("scripts/a.lua", "play(\"assets/a.png\")\n\nload(\"assets/\" .. file)\n");
    const wide = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, wide);
    try expectEqual(2, wide.len);
    // Named, and the pattern fits it too.
    try expectEqual(2, wide[0].used_by);
    try expect(!wide[0].may_be_used);
    try expectEqualStrings("scripts/a.lua:1", wide[0].used_in);
    try expectEqual(1, wide[1].used_by);
    try expect(wide[1].may_be_used);
    try expectEqualStrings("scripts/a.lua:3", wide[1].used_in);
    for (wide) |*summary| try std.testing.expectError(error.InvalidField, fixture.ops().removeAsset(.{ .path = summary.path }));

    // A text that a path is compared with is no use of any file.
    try project.writeFile("scripts/a.lua", "play(\"assets/a.png\")\nif path:sub(1, 7) == \"assets/\" then load(path) end\n");
    const tested = try fixture.ops().listAssets(allocator);
    defer Session.freeAssetSummaries(allocator, tested);
    try expectEqual(1, tested[0].used_by);
    try expectEqual(0, tested[1].used_by);
    try expect(!tested[1].may_be_used);
    try expectEqualStrings("", tested[1].used_in);
    try fixture.ops().removeAsset(.{ .path = "assets/b.png" });
    try expect(!project.exists("assets/b.png"));
}

test "remove_asset refuses a file that anything of the project has the name of" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    for ([_]struct { []const u8, []const u8 }{
        .{ "data/prices.json", "{\"assets/a.png\":3}" },
        .{ "data/prices.csv", "name,price\na.png,3\n" },
        .{ "scripts/a.lua", "load(\"assets/A.png\")" },
        .{ "scripts/a.lua", "load([[assets/a.png]])" },
    }) |case| {
        errdefer std.debug.print("of {s}: {s}\n", .{ case[0], case[1] });
        try project.writeFile("assets/a.png", "a");
        try project.writeFile(case[0], case[1]);
        try std.testing.expectError(error.InvalidField, fixture.ops().removeAsset(.{ .path = "assets/a.png" }));
        try project.writeFile(case[0], "");
    }
    try fixture.ops().removeAsset(.{ .path = "assets/a.png" });
}

test "an unused asset is removed without --force" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const png_bytes = try checkerBytes();
    defer allocator.free(png_bytes);
    const source = try fixture.drop("spare.png", png_bytes);
    defer allocator.free(source);
    const imported = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, imported);

    try fixture.ops().removeAsset(.{ .path = imported.asset_path });
    try expect(!fixture.session.project.exists(imported.asset_path));
}

test "the plane primitive the importer scales against is the renderer's own size" {
    // `ops.zig` cannot import the GPU layer, so it states the number; this is
    // the seam that keeps the two from drifting.
    try expectEqual(@as(f32, 10.0), Session.world_plane_size);
}

// ─── A model's and a clip's sidecar, after the import (docs/ASSETS.md) ─────

test "import_asset writes a centimetre model's scale into its sidecar, so every use of the file is metres" {
    // The baseline run (docs/GAME_QUALITY.md, shortfall 5): the agent imported
    // the Khronos Fox WITHOUT a drop point, named it from a MeshRenderer of
    // its own, and got a fox a hundred times too big — the ladder's answer
    // had gone onto an entity that was never made.
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const fox = try fixtures.boxGlb(allocator, .{ 20, 70, 20 });
    defer allocator.free(fox);
    const source = try fixture.drop("fox.glb", fox);
    defer allocator.free(source);

    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);
    const settings = import_settings.read(allocator, &fixture.session.project, result.asset_path);
    try expectEqual(@as(f32, 0.01), settings.scale);
    // Measured as it loads: 1.4 m tall, wherever it is used.
    const loaded = try @import("../assets/import.zig").inspectInProject(allocator, &fixture.session.project, result.asset_path);
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), loaded.extent()[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), result.size.?[1], 1e-4);
    try expectEqual(@as(f32, 0.01), result.scale);
}

test "import_asset brings a quantized rig in at the size it is drawn, not a thousand times smaller" {
    // gltfpack's 4 m tube: 16-bit positions, and the scale that undoes them in
    // the inverse bind matrices. Measured raw it was 16383 units tall, so the
    // ladder took it for millimetres.
    const rest_pose = @import("../assets/gltf_rest_pose_tests.zig");
    const gltf = @import("../assets/gltf.zig");
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const tube = try (rest_pose.Rig{}).file();
    defer allocator.free(tube);
    const source = try fixture.drop("tube.gltf", tube);
    defer allocator.free(source);
    const result = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, result);

    const settings = import_settings.read(allocator, &fixture.session.project, result.asset_path);
    var model = try gltf.parse(allocator, tube, null, null);
    defer model.deinit();
    try model.applyImport(settings.modelImport());
    const at_rest = model.bounds().?;
    const animated = try rest_pose.posedBounds(&model, 0);
    errdefer std.debug.print("import says {d} m tall at scale {d}; drawn {d} m at rest, {d} m animated\n", .{
        result.size.?[1], settings.scale, at_rest.max[1] - at_rest.min[1], animated.max[1] - animated.min[1],
    });
    for ([_]f32{ result.size.?[1], animated.max[1] - animated.min[1], at_rest.max[1] - at_rest.min[1] }) |height| {
        try std.testing.expectApproxEqAbs(rest_pose.tall, height, 1e-3);
    }
    try expectEqual(@as(f32, 1), settings.scale);
}

test "a second drop of a model its sidecar already scaled is not shrunk twice" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    // 140 units tall, the Khronos Fox's size: the ladder reads centimetres.
    const fox = try fixtures.boxGlb(allocator, .{ 20, 70, 20 });
    defer allocator.free(fox);
    const source = try fixture.drop("fox.glb", fox);
    defer allocator.free(source);

    const first = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 0, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, first);
    // The import brought the FILE to metres through its sidecar, so the
    // entity it made is at scale 1 and stands on the point.
    try expectEqual(@as(f32, 0.01), import_settings.read(allocator, &fixture.session.project, first.asset_path).scale);
    const first_transform = fixture.session.world.getComponent(first.entity.?, components.Transform).?;
    try expectEqual(@as(f32, 1), first_transform.scale[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), first_transform.position[1], 1e-4);

    // Dropped again: the model is already 1.4 m as loaded, so the entity
    // must not shrink it a second time, and it still stands on the point it
    // was dropped on (its as-loaded bottom is 0.7 below its origin).
    const second = try fixture.ops().importAsset(allocator, .{ .source_path = source, .place = .{ 3, 0, 0 }, .checkpoint = false });
    defer Session.freeImportResult(allocator, second);
    try expect(second.deduplicated);
    const second_transform = fixture.session.world.getComponent(second.entity.?, components.Transform).?;
    try expectEqual(@as(f32, 1), second_transform.scale[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), second_transform.position[1], 1e-4);
}

test "a sidecar edit reaches the session's physics and audio, not only the renderer" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try session.project.writeFile("assets/models/floor.glb", cube);
    const clip = try std.fs.path.join(allocator, &.{ fixture.root, "assets", "sounds", "hum.wav" });
    defer allocator.free(clip);
    try std.Io.Dir.cwd().createDirPath(blocking_io.io(), std.fs.path.dirname(clip).?);
    try @import("../audio/audio.zig").wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.5, 220);

    const floor = try fixture.ops().spawn(.{
        .name = "Floor",
        .components_json =
        \\{"Transform":{},"RigidBody":{"motion":"static"},"Collider":{"shape":"mesh","mesh":"assets/models/floor.glb"}}
        ,
    });
    const speaker = try fixture.ops().spawn(.{
        .name = "Speaker",
        .components_json =
        \\{"AudioSource":{"clip":"assets/sounds/hum.wav","looping":true}}
        ,
    });
    _ = floor;

    // One played frame builds the floor's collision mesh; audio is synced on
    // every tick, played or not.
    try fixture.ops().setPlayState(.playing);
    session.tick(Session.fixed_dt);
    try fixture.ops().setPlayState(.stopped);
    session.tick(Session.fixed_dt);
    const meshes = &session.physics.?.backend.three_d.meshes;
    try expectEqual(@as(usize, 1), meshes.entries.count());
    const engine = session.audio.?;
    try expect(engine.hasSound(speaker));

    // The watcher's door for a changed sidecar: what the file on disk now
    // says reaches the collider and the sound, not just the picture.
    try import_settings.write(allocator, &session.project, "assets/models/floor.glb", .{ .scale = 2 });
    session.onAssetChanged("assets/models/floor.glb.import.json", .modified);
    try expectEqual(@as(usize, 0), meshes.entries.count());

    try import_settings.write(allocator, &session.project, "assets/sounds/hum.wav", .{ .normalize = true });
    session.onAssetChanged("assets/sounds/hum.wav.import.json", .modified);
    try expect(!engine.hasSound(speaker));
    // ...and the next tick builds it again, from the file as it is now.
    session.tick(Session.fixed_dt);
    try expect(engine.hasSound(speaker));
}
