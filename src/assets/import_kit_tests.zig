//! `assets/import_kit.zig`: a kit — a folder, a ZIP, several loose files — comes
//! in as one call in a layout that keeps a model's own files resolving, takes
//! only what was asked for, copies nothing twice, never overwrites, refuses an
//! archive that lies, and writes down the scale a centimetre model needs.
const std = @import("std");
const kit = @import("import_kit.zig");
const gltf = @import("gltf.zig");
const fixtures = @import("fixtures.zig");
const zip_fixtures = @import("zip_fixtures.zig");
const import_settings = @import("import_settings.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const fox_bytes = @embedFile("fixtures/Fox.glb");

/// A project, and a downloads folder outside it.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    downloads: []u8,
    project: project_mod.Project,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const downloads = try std.fs.path.join(allocator, &.{ buffer[0..length], "downloads" });
        errdefer allocator.free(downloads);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), downloads);
        const project = try project_mod.Project.createWithOptions(allocator, root, "empty", "KitTest", .{ .git = false });
        return .{ .tmp = tmp, .root = root, .downloads = downloads, .project = project };
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        allocator.free(self.root);
        allocator.free(self.downloads);
        self.tmp.cleanup();
    }

    /// Write `bytes` at `rel` under the downloads folder; the absolute path.
    fn drop(self: *Sandbox, rel: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.downloads, rel });
        errdefer allocator.free(path);
        const io = blocking_io.io();
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return path;
    }

    fn import(self: *Sandbox, sources: []const kit.Source, options: kit.Options) !kit.Report {
        var diag = kit.Diag{};
        return kit.importKit(allocator, &self.project, sources, options, &diag) catch |err| {
            std.debug.print("\nimport refused: {s}: {s}\n", .{ @errorName(err), diag.message() });
            return err;
        };
    }

    fn read(self: *Sandbox, rel: []const u8) ![]u8 {
        return self.project.readFile(allocator, rel, 64 * 1024 * 1024);
    }
};

/// A one-triangle GLB whose base colour is the image at `image_uri` (an
/// external file, as Kenney's GLBs name `Textures/colormap.png`).
fn glbNaming(image_uri: []const u8) ![]u8 {
    var bin: [36]u8 = undefined;
    for ([9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},
        \\"buffers":[{{"byteLength":36}}],
        \\"bufferViews":[{{"buffer":0,"byteLength":36}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}}],
        \\"images":[{{"uri":{f}}}],
        \\"textures":[{{"source":0}}],
        \\"materials":[{{"pbrMetallicRoughness":{{"baseColorTexture":{{"index":0}}}}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"material":0}}]}}],
        \\"nodes":[{{"mesh":0}}],"scenes":[{{"nodes":[0]}}]}}
    , .{std.json.fmt(image_uri, .{})});
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, &bin);
}

const kenney_license =
    \\    Platformer Kit (4.0)
    \\    Created/distributed by Kenney (www.kenney.nl)
    \\    License: (Creative Commons Zero, CC0)
    \\    http://creativecommons.org/publicdomain/zero/1.0/
;

/// The files of a Kenney-shaped kit: the GLBs (naming their colour map) under
/// `Models/GLB format/`, the same models as FBX and OBJ, a preview, a licence.
const KitFiles = struct {
    block: []u8,
    flag: []u8,
    colormap: []u8,
    preview: []u8,

    fn init() !KitFiles {
        const block = try glbNaming("Textures/colormap.png");
        errdefer allocator.free(block);
        const flag = try fixtures.boxGlb(allocator, .{ 0.1, 0.5, 0.1 });
        errdefer allocator.free(flag);
        const colormap = try fixtures.checkerPng(allocator, 2, 4, .{ 200, 60, 40, 255 }, .{ 40, 160, 60, 255 });
        errdefer allocator.free(colormap);
        const preview = try fixtures.checkerPng(allocator, 4, 4, .{ 9, 9, 9, 255 }, .{ 99, 99, 99, 255 });
        return .{ .block = block, .flag = flag, .colormap = colormap, .preview = preview };
    }

    fn deinit(self: *KitFiles) void {
        allocator.free(self.block);
        allocator.free(self.flag);
        allocator.free(self.colormap);
        allocator.free(self.preview);
    }

    fn entries(self: *const KitFiles, top: []const u8, buffer: *[7]zip_fixtures.File, names: *[7][96]u8) []zip_fixtures.File {
        const rels = [_][]const u8{
            "License.txt",
            "Preview.png",
            "Models/GLB format/block.glb",
            "Models/GLB format/flag.glb",
            "Models/GLB format/Textures/colormap.png",
            "Models/FBX format/block.fbx",
            "Models/OBJ format/block.obj",
        };
        const contents = [_][]const u8{ kenney_license, self.preview, self.block, self.flag, self.colormap, "Kaydara FBX Binary", "v 0 0 0" };
        for (rels, contents, 0..) |rel, bytes, index| {
            const name = std.fmt.bufPrint(&names[index], "{s}{s}{s}", .{ top, if (top.len > 0) "/" else "", rel }) catch unreachable;
            buffer[index] = .{ .name = name, .bytes = bytes, .deflate = index % 2 == 0 };
        }
        return buffer[0..rels.len];
    }
};

fn findPlaced(report: *const kit.Report, path: []const u8) ?kit.Placed {
    for (report.placed) |placed| {
        if (std.mem.eql(u8, placed.path, path)) return placed;
    }
    return null;
}

fn skippedReason(report: *const kit.Report, needle: []const u8) ?[]const u8 {
    for (report.skipped) |skipped| {
        if (std.mem.indexOf(u8, skipped.name, needle) != null) return skipped.reason;
    }
    return null;
}

fn skippedMentions(report: *const kit.Report, needle: []const u8) bool {
    for (report.skipped) |skipped| {
        if (std.mem.indexOf(u8, skipped.name, needle) != null) return true;
    }
    return false;
}

test "a Kenney-shaped folder lands as one kit: its GLBs and the colour map they name, the FBX and OBJ left behind" {
    var box = try Sandbox.init();
    defer box.deinit();
    var files = try KitFiles.init();
    defer files.deinit();
    var entry_buffer: [7]zip_fixtures.File = undefined;
    var names: [7][96]u8 = undefined;
    for (files.entries("kenney_platformer-kit", &entry_buffer, &names)) |entry| allocator.free(try box.drop(entry.name, entry.bytes));
    const folder = try std.fs.path.join(allocator, &.{ box.downloads, "kenney_platformer-kit" });
    defer allocator.free(folder);

    var report = try box.import(&.{.{ .path = folder }}, .{ .kinds = kit.KindFilter.parse("models").? });
    defer report.deinit();

    // The folders every taken file shared (`Models/GLB format/`) came off;
    // the colour map is still beside the GLBs, under the name they use.
    try expectEqual(@as(usize, 1), report.folders.len);
    try expectEqualStrings("assets/kenney_platformer-kit", report.folders[0]);
    const block = findPlaced(&report, "assets/kenney_platformer-kit/block.glb").?;
    try expectEqual(@as(?@import("import.zig").Kind, .model), block.kind);
    try expect(!block.deduplicated);
    const colormap = findPlaced(&report, "assets/kenney_platformer-kit/Textures/colormap.png").?;
    try expect(colormap.dependency);
    try expect(findPlaced(&report, "assets/kenney_platformer-kit/flag.glb") != null);
    // A preview was not asked for; FBX and OBJ are not formats the engine reads.
    try expect(findPlaced(&report, "assets/kenney_platformer-kit/Preview.png") == null);
    try expect(skippedMentions(&report, "*.fbx"));
    try expect(skippedMentions(&report, "*.obj"));
    // Each says why: a preview is a picture nobody asked for, an FBX is a
    // format the engine does not read (found on the live drive: the preview
    // was called unreadable).
    try expectEqualStrings("not among the kinds asked for", skippedReason(&report, "*.png").?);
    try expectEqualStrings("not a format the engine reads", skippedReason(&report, "*.fbx").?);
    try expectEqual(@as(usize, 3), report.written());

    // The model loads from the project with its texture, as the renderer will.
    const absolute = try box.project.resolve(allocator, "assets/kenney_platformer-kit/block.glb");
    defer allocator.free(absolute);
    var model = try gltf.loadFile(allocator, absolute, null);
    defer model.deinit();
    try expect(model.images.len == 1 and model.images[0].bytes != null);

    // The kit's own licence file says CC0, and the credit goes on the folder.
    try expectEqual(@as(usize, 1), report.detected.len);
    try expectEqualStrings("CC0-1.0", report.detected[0].license);
    try expectEqualStrings("assets/kenney_platformer-kit/", report.detected[0].folder);
    try expectEqual(@as(usize, 1), report.credit_paths.len);
    try expectEqualStrings("assets/kenney_platformer-kit/", report.credit_paths[0]);
}

test "the same kit as a ZIP lands the same way, and a second import writes nothing" {
    var box = try Sandbox.init();
    defer box.deinit();
    var files = try KitFiles.init();
    defer files.deinit();
    var entry_buffer: [7]zip_fixtures.File = undefined;
    var names: [7][96]u8 = undefined;
    const archive = try zip_fixtures.build(allocator, files.entries("kenney_platformer-kit", &entry_buffer, &names));
    defer allocator.free(archive);
    const path = try box.drop("kenney_platformer-kit.zip", archive);
    defer allocator.free(path);

    var first = try box.import(&.{.{ .path = path }}, .{ .kinds = kit.KindFilter.parse("model").? });
    defer first.deinit();
    try expectEqualStrings("assets/kenney_platformer-kit", first.folders[0]);
    const copied = try box.read("assets/kenney_platformer-kit/Textures/colormap.png");
    defer allocator.free(copied);
    try expectEqualStrings(files.colormap, copied);
    try expectEqual(@as(usize, 3), first.written());

    // In memory (a download) and again from disk: the same folder, nothing new.
    var again = try box.import(&.{.{ .memory = .{ .name = "kenney_platformer-kit.zip", .bytes = archive } }}, .{ .kinds = kit.KindFilter.parse("model").? });
    defer again.deinit();
    try expectEqualStrings("assets/kenney_platformer-kit", again.folders[0]);
    try expectEqual(@as(usize, 0), again.written());
    try expect(!box.project.exists("assets/kenney_platformer-kit_2"));
}

test "a different kit of the same name never overwrites: it lands in its own folder" {
    var box = try Sandbox.init();
    defer box.deinit();
    const first = try fixtures.checkerPng(allocator, 2, 2, .{ 255, 0, 0, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(first);
    const second = try fixtures.checkerPng(allocator, 2, 2, .{ 0, 0, 255, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(second);
    const one = try zip_fixtures.build(allocator, &.{.{ .name = "tiles/grass.png", .bytes = first }});
    defer allocator.free(one);
    const two = try zip_fixtures.build(allocator, &.{.{ .name = "tiles/grass.png", .bytes = second }});
    defer allocator.free(two);

    var a = try box.import(&.{.{ .memory = .{ .name = "a.zip", .bytes = one } }}, .{});
    defer a.deinit();
    var b = try box.import(&.{.{ .memory = .{ .name = "b.zip", .bytes = two } }}, .{});
    defer b.deinit();
    try expectEqualStrings("assets/tiles", a.folders[0]);
    try expectEqualStrings("assets/tiles_2", b.folders[0]);
    const kept = try box.read("assets/tiles/grass.png");
    defer allocator.free(kept);
    try expectEqualStrings(first, kept);
}

test "loose files land in their kinds' folders, and bytes the project holds are not copied again" {
    var box = try Sandbox.init();
    defer box.deinit();
    const picture = try fixtures.checkerPng(allocator, 2, 2, .{ 10, 20, 30, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(picture);
    const wav = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt ";
    const picture_path = try box.drop("stone.png", picture);
    defer allocator.free(picture_path);
    const sound_path = try box.drop("jump.wav", wav);
    defer allocator.free(sound_path);
    const notes = try box.drop("notes.txt", "hello");
    defer allocator.free(notes);
    try box.project.writeFile("assets/textures/already.png", picture);

    var report = try box.import(&.{ .{ .path = picture_path }, .{ .path = sound_path }, .{ .path = notes } }, .{});
    defer report.deinit();
    const stone = findPlaced(&report, "assets/textures/already.png").?;
    try expect(stone.deduplicated);
    try expect(!box.project.exists("assets/textures/stone.png"));
    try expect(findPlaced(&report, "assets/sounds/jump.wav") != null);
    try expect(skippedMentions(&report, "notes.txt"));
    // Loose files carry their own credit, not a folder's.
    try expectEqual(@as(usize, 2), report.credit_paths.len);
    try expectEqual(@as(usize, 0), report.folders.len);
}

test "a JPEG lands like a PNG: alone, and as the texture a kit's model names" {
    var box = try Sandbox.init();
    defer box.deinit();
    const photo = jpegSeed("420-35x27.jpg");
    const path = try box.drop("brick.jpeg", photo);
    defer allocator.free(path);
    const block = try glbNaming("Textures/wood.jpg");
    defer allocator.free(block);
    const inside = try box.drop("kit/block.glb", block);
    defer allocator.free(inside);
    const wood = try box.drop("kit/Textures/wood.jpg", jpegSeed("444-35x27.jpg"));
    defer allocator.free(wood);
    const folder = std.fs.path.dirname(inside).?;

    var report = try box.import(&.{ .{ .path = path }, .{ .path = folder } }, .{});
    defer report.deinit();
    try expect(findPlaced(&report, "assets/textures/brick.jpeg") != null);
    try expect(findPlaced(&report, "assets/kit/block.glb") != null);
    try expect(findPlaced(&report, "assets/kit/Textures/wood.jpg") != null);
    for (report.skipped) |line| {
        std.debug.print("skipped: {s}: {s}\n", .{ line.name, line.reason });
        return error.TestUnexpectedResult;
    }
}

test "a kit's picture longer than a texture may be lands, and the report says what is drawn" {
    var box = try Sandbox.init();
    defer box.deinit();
    const rgba = try allocator.alloc(u8, 4 * 10_000 * 4);
    defer allocator.free(rgba);
    @memset(rgba, 90);
    const tall = try @import("../image/png.zig").encodeRgba(allocator, 4, 10_000, rgba);
    defer allocator.free(tall);
    const path = try box.drop("kit/tall.png", tall);
    defer allocator.free(path);
    var report = try box.import(&.{.{ .path = std.fs.path.dirname(path).? }}, .{});
    defer report.deinit();
    try expect(findPlaced(&report, "assets/kit/tall.png") != null);
    for (report.warnings) |warning| {
        if (std.mem.indexOf(u8, warning, "tall.png: 4x10000 pixels are more than a texture holds (8192 on a side), so it is drawn from a copy of 2x5000") != null) break;
    } else return error.NothingSaid;
}

test "what a kit's models ask for that the engine leaves out is one warning, however many ask" {
    var box = try Sandbox.init();
    defer box.deinit();
    var folder: []const u8 = "";
    for ([_][]const u8{ "kit/a.glb", "kit/b.glb", "kit/c.glb" }) |name| {
        const glb = try gltf.encodeGlb(allocator, "{\"asset\":{\"version\":\"2.0\"},\"extensionsUsed\":[\"KHR_materials_dispersion\"]}", &.{});
        defer allocator.free(glb);
        const path = try box.drop(name, glb);
        defer allocator.free(path);
        if (folder.len == 0) folder = try allocator.dupe(u8, std.fs.path.dirname(path).?);
    }
    defer allocator.free(folder);
    const packed_glb = try gltf.encodeGlb(allocator, "{\"asset\":{\"version\":\"2.0\"},\"extensionsRequired\":[\"KHR_node_hover\"]}", &.{});
    defer allocator.free(packed_glb);
    const refused = try box.drop("kit/d.glb", packed_glb);
    defer allocator.free(refused);

    var report = try box.import(&.{.{ .path = folder }}, .{});
    defer report.deinit();
    var said: usize = 0;
    for (report.warnings) |line| {
        if (std.mem.indexOf(u8, line, "KHR_materials_dispersion") == null) continue;
        said += 1;
        try expect(std.mem.startsWith(u8, line, "a.glb and 2 more: "));
    }
    try expectEqual(@as(usize, 1), said);
    try expectEqual(@as(usize, 1), report.skipped.len);
    try expect(std.mem.indexOf(u8, report.skipped[0].reason, "KHR_node_hover") != null);
}

/// A JPEG from the fuzz corpus: 35 x 27 (`src/image/jpeg_tests.zig`).
fn jpegSeed(name: []const u8) []const u8 {
    for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    @panic("no such seed");
}

test "into puts everything under one folder of the caller's naming, and within takes one folder of a kit" {
    var box = try Sandbox.init();
    defer box.deinit();
    var files = try KitFiles.init();
    defer files.deinit();
    var entry_buffer: [7]zip_fixtures.File = undefined;
    var names: [7][96]u8 = undefined;
    const archive = try zip_fixtures.build(allocator, files.entries("", &entry_buffer, &names));
    defer allocator.free(archive);

    var report = try box.import(&.{.{ .memory = .{ .name = "platformer.zip", .bytes = archive } }}, .{ .into = "assets/kits/platformer", .within = "Models/GLB format" });
    defer report.deinit();
    try expectEqualStrings("assets/kits/platformer", report.folders[0]);
    try expect(findPlaced(&report, "assets/kits/platformer/block.glb") != null);
    try expect(findPlaced(&report, "assets/kits/platformer/Textures/colormap.png") != null);
    // Outside `within`: not taken, though a picture is a kind asked for.
    try expect(findPlaced(&report, "assets/kits/platformer/Preview.png") == null);

    var diag = kit.Diag{};
    try std.testing.expectError(error.InvalidOption, kit.importKit(allocator, &box.project, &.{.{ .memory = .{ .name = "p.zip", .bytes = archive } }}, .{ .into = "../outside" }, &diag));
    try std.testing.expectError(error.InvalidOption, kit.importKit(allocator, &box.project, &.{.{ .memory = .{ .name = "p.zip", .bytes = archive } }}, .{ .within = "Models/../.." }, &diag));
}

test "a model naming a texture the kit lacks is skipped with the reason; the rest still lands" {
    var box = try Sandbox.init();
    defer box.deinit();
    const orphan = try glbNaming("Textures/missing.png");
    defer allocator.free(orphan);
    const fine = try fixtures.boxGlb(allocator, .{ 0.5, 0.5, 0.5 });
    defer allocator.free(fine);
    const archive = try zip_fixtures.build(allocator, &.{
        .{ .name = "props/orphan.glb", .bytes = orphan },
        .{ .name = "props/crate.glb", .bytes = fine },
        .{ .name = "props/broken.png", .bytes = "not a png" },
    });
    defer allocator.free(archive);
    var report = try box.import(&.{.{ .memory = .{ .name = "props.zip", .bytes = archive } }}, .{});
    defer report.deinit();
    try expect(findPlaced(&report, "assets/props/crate.glb") != null);
    try expect(!box.project.exists("assets/props/orphan.glb"));
    try expect(skippedMentions(&report, "orphan.glb"));
    try expect(skippedMentions(&report, "broken.png"));
}

test "an archive whose entry climbs out is refused whole, and nothing is written" {
    var box = try Sandbox.init();
    defer box.deinit();
    const picture = try fixtures.checkerPng(allocator, 2, 2, .{ 10, 20, 30, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(picture);
    const archive = try zip_fixtures.build(allocator, &.{
        .{ .name = "kit/fine.png", .bytes = picture },
        .{ .name = "kit/../../evil.png", .bytes = picture },
    });
    defer allocator.free(archive);
    var diag = kit.Diag{};
    try std.testing.expectError(error.BadArchive, kit.importKit(allocator, &box.project, &.{.{ .memory = .{ .name = "kit.zip", .bytes = archive } }}, .{}, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "climbs out") != null);
    try expect(!box.project.exists("assets/kit"));
}

test "the Khronos Fox, in centimetres, gets the scale in its sidecar: every use of it is metres" {
    var box = try Sandbox.init();
    defer box.deinit();
    const source = try box.drop("Fox.glb", fox_bytes);
    defer allocator.free(source);
    var report = try box.import(&.{.{ .path = source }}, .{});
    defer report.deinit();
    const fox = findPlaced(&report, "assets/models/Fox.glb").?;
    try expectEqual(@as(f32, 0.01), fox.scale);
    const settings = import_settings.read(allocator, &box.project, "assets/models/Fox.glb");
    try expectEqual(@as(f32, 0.01), settings.scale);
    // Measured as it loads: a fox about a metre and a half long, under a metre tall.
    const size = fox.size.?;
    try expect(size[1] > 0.5 and size[1] < 1.5);
    try expect(@max(size[0], size[2]) > 1 and @max(size[0], size[2]) < 2);
}

test "fit_height stands a model that tall through its sidecar, and says so" {
    var box = try Sandbox.init();
    defer box.deinit();
    var report = try box.import(&.{.{ .memory = .{ .name = "Fox.glb", .bytes = fox_bytes } }}, .{ .fit_height = 0.5 });
    defer report.deinit();
    const fox = findPlaced(&report, "assets/models/Fox.glb").?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fox.size.?[1], 1e-3);
    const settings = import_settings.read(allocator, &box.project, "assets/models/Fox.glb");
    try std.testing.expectApproxEqAbs(fox.scale, settings.scale, 1e-6);
    var said = false;
    for (report.warnings) |line| {
        if (std.mem.indexOf(u8, line, "stands 0.50 m") != null) said = true;
    }
    try expect(said);

    var diag = kit.Diag{};
    try std.testing.expectError(error.InvalidOption, kit.importKit(allocator, &box.project, &.{.{ .memory = .{ .name = "Fox.glb", .bytes = fox_bytes } }}, .{ .fit_height = -1 }, &diag));
}

test "a kit's sprite sheet gets its grid, and a metre-sized model no sidecar" {
    var box = try Sandbox.init();
    defer box.deinit();
    // Two opaque 4x4 cells either side of a transparent gutter.
    const width: u32 = 4 * 2 + 3;
    const height: u32 = 6;
    var pixels: [width * height * 4]u8 = @splat(0);
    for (0..2) |cell| {
        for (1..5) |row| {
            for (0..4) |column| pixels[(row * width + 1 + cell * 5 + column) * 4 + 3] = 255;
        }
    }
    const sheet = try @import("../image/png.zig").encodeRgba(allocator, width, height, &pixels);
    defer allocator.free(sheet);
    const crate = try fixtures.boxGlb(allocator, .{ 0.5, 0.5, 0.5 });
    defer allocator.free(crate);
    const archive = try zip_fixtures.build(allocator, &.{
        .{ .name = "hero/run.png", .bytes = sheet },
        .{ .name = "hero/crate.glb", .bytes = crate },
    });
    defer allocator.free(archive);
    var report = try box.import(&.{.{ .memory = .{ .name = "hero.zip", .bytes = archive } }}, .{});
    defer report.deinit();
    const settings = import_settings.read(allocator, &box.project, "assets/hero/run.png");
    try expectEqual(@as(u32, 2), settings.sprite_sheet.grid.columns);
    try expect(!box.project.exists("assets/hero/crate.glb.import.json"));
    try expectEqual(@as(f32, 1), findPlaced(&report, "assets/hero/crate.glb").?.scale);
}

test "a kind list names kinds, and refuses a word that names none" {
    const models = kit.KindFilter.parse("models").?;
    try expect(models.model and !models.texture and !models.sound);
    const two = kit.KindFilter.parse("texture, sound").?;
    try expect(two.texture and two.sound and !two.model);
    try expect(kit.KindFilter.parse("meshes,skies").?.hdri);
    try expect(kit.KindFilter.parse("videos") == null);
    try expect(kit.KindFilter.parse("") == null);
}
