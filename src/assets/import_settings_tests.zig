//! `assets/import_settings.zig`: the sidecar round-trips, refuses what it does
//! not understand, and the sprite-sheet detector only fires on a real grid.
const std = @import("std");
const settings_mod = @import("import_settings.zig");
const png = @import("../image/png.zig");
const project_mod = @import("../project/project.zig");
const validate = @import("../project/validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const Settings = settings_mod.Settings;

fn parseOk(json: []const u8) !Settings {
    var diag = settings_mod.Diag{};
    return settings_mod.parse(allocator, json, &diag) catch |err| {
        std.debug.print("unexpected parse failure: {s}: {s}\n", .{ @errorName(err), diag.message() });
        return err;
    };
}

fn parseFails(json: []const u8, expected: anyerror) ![]const u8 {
    var diag = settings_mod.Diag{};
    try std.testing.expectError(expected, settings_mod.parse(allocator, json, &diag));
    try std.testing.expect(diag.message().len > 0);
    return diag.message();
}

test "an empty sidecar is the defaults, and the defaults encode to nothing" {
    const parsed = try parseOk("{}");
    try std.testing.expect(parsed.isDefault());
    try std.testing.expect(try settings_mod.encode(allocator, parsed) == null);
}

test "every field round-trips through encode and parse" {
    const authored = Settings{
        .color_space = .linear,
        .filter = .nearest,
        .mipmaps = false,
        .sprite_sheet = .{ .grid = .{ .columns = 4, .rows = 2 } },
        .scale = 0.001,
        .up_axis = .z,
        .merge = true,
        .loop_start = 1.5,
        .loop_end = 8,
        .normalize = true,
        .source = .of("crate.fbx"),
        .source_id = 0xfb,
    };
    const json = (try settings_mod.encode(allocator, authored)).?;
    defer allocator.free(json);
    const parsed = try parseOk(json);
    try std.testing.expectEqual(authored, parsed);
}

test "only the keys that differ from a default are written" {
    const json = (try settings_mod.encode(allocator, .{ .mipmaps = false })).?;
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "mipmaps") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "color_space") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "scale") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "sprite_sheet") == null);
}

test "sprite_sheet takes \"auto\" or a grid, and nothing else" {
    const auto = try parseOk("{\"sprite_sheet\": \"auto\"}");
    try std.testing.expectEqual(settings_mod.SpriteSheet.auto, auto.sprite_sheet);

    const grid = try parseOk("{\"sprite_sheet\": {\"columns\": 8, \"rows\": 3}}");
    try std.testing.expectEqual(@as(u32, 8), grid.sprite_sheet.grid.columns);
    try std.testing.expectEqual(@as(u32, 3), grid.sprite_sheet.grid.rows);

    _ = try parseFails("{\"sprite_sheet\": {\"columns\": 8}}", error.InvalidField);
    _ = try parseFails("{\"sprite_sheet\": {\"columns\": 8, \"rows\": 0}}", error.InvalidField);
    _ = try parseFails("{\"sprite_sheet\": {\"columns\": 8, \"rows\": 2.5}}", error.InvalidField);
    _ = try parseFails("{\"sprite_sheet\": {\"columns\": 8, \"rows\": 2, \"depth\": 1}}", error.InvalidField);
    _ = try parseFails("{\"sprite_sheet\": 4}", error.InvalidField);
}

test "a misspelt key is an error that names it, not a silent no-op" {
    const message = try parseFails("{\"mipmap\": false}", error.InvalidField);
    try std.testing.expect(std.mem.indexOf(u8, message, "mipmap") != null);
}

test "values are checked: enums, signs and the loop range" {
    _ = try parseFails("{\"color_space\": \"srbg\"}", error.InvalidField);
    _ = try parseFails("{\"filter\": true}", error.InvalidField);
    _ = try parseFails("{\"scale\": 0}", error.InvalidField);
    _ = try parseFails("{\"scale\": -2}", error.InvalidField);
    _ = try parseFails("{\"loop_start\": -1}", error.InvalidField);
    // A loop that ends before it starts is the classic copy-paste error.
    _ = try parseFails("{\"loop_start\": 4, \"loop_end\": 2}", error.InvalidField);
    // 0 means "the end of the file", so it is allowed alongside any start.
    const open_ended = try parseOk("{\"loop_start\": 4}");
    try std.testing.expectEqual(@as(f32, 0), open_ended.loop_end);
}

test "the model keys become the loader's import options" {
    const options = (Settings{ .scale = 0.01, .up_axis = .z, .merge = true }).modelImport();
    try std.testing.expectEqual(@as(f32, 0.01), options.scale);
    try std.testing.expect(options.z_up);
    try std.testing.expect(options.merge);
    // The defaults are the loader's "change nothing".
    try std.testing.expect((Settings{}).modelImport().isNone());
    // A texture's or a sound's keys never move a model.
    try std.testing.expect((Settings{ .filter = .nearest, .normalize = true, .loop_start = 2 }).modelImport().isNone());
}

test "write refuses a sidecar the parser would refuse, and leaves the file alone" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/models/fox.glb", "stand-in");
    try settings_mod.write(allocator, &host.project, "assets/models/fox.glb", .{ .scale = 0.01 });

    // A zero scale is what typing 0 into the card's Scale row produced: a file
    // that every loader then refused, so the model silently came back at 1.
    try std.testing.expectError(error.InvalidField, settings_mod.write(allocator, &host.project, "assets/models/fox.glb", .{ .scale = 0 }));
    try std.testing.expectError(error.InvalidField, settings_mod.write(allocator, &host.project, "assets/models/fox.glb", .{ .loop_start = 4, .loop_end = 2 }));
    try std.testing.expectError(error.InvalidField, settings_mod.write(allocator, &host.project, "assets/models/fox.glb", .{ .loop_start = std.math.nan(f32) }));
    // What was there before is still there.
    const kept = settings_mod.read(allocator, &host.project, "assets/models/fox.glb");
    try std.testing.expectEqual(@as(f32, 0.01), kept.scale);
}

test "scene guard: a sidecar that does not load is not written over" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/models/fox.glb", "stand-in");
    const path = try settings_mod.sidecarPath(allocator, "assets/models/fox.glb");
    defer allocator.free(path);
    const broken = "{\"scale\":0.01,\"from_a_newer_zigame\":true}";
    try host.project.writeFile(path, broken);
    for ([_]settings_mod.Settings{ .{ .scale = 2 }, .{} }) |settings| {
        if (settings_mod.write(allocator, &host.project, "assets/models/fox.glb", settings)) |_| return error.WrittenOver else |_| {}
        const held = try host.project.readFile(allocator, path, 1 << 16);
        defer allocator.free(held);
        try std.testing.expectEqualStrings(broken, held);
    }
}

test "readAbsolute reads the sidecar beside an absolute path, and defaults otherwise" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/sounds/loop.wav", "stand-in");
    try host.project.writeFile("assets/sounds/loop.wav.import.json", "{\"loop_start\": 1.5, \"normalize\": true}\n");
    try host.project.writeFile("assets/sounds/typo.wav.import.json", "{\"normalise\": true}\n");

    const clip = try host.project.resolve(allocator, "assets/sounds/loop.wav");
    defer allocator.free(clip);
    const read = settings_mod.readAbsolute(allocator, clip);
    try std.testing.expectEqual(@as(f32, 1.5), read.loop_start);
    try std.testing.expect(read.normalize);

    // No sidecar, and a sidecar with a misspelt key: both are the defaults.
    const bare = try host.project.resolve(allocator, "assets/sounds/none.wav");
    defer allocator.free(bare);
    try std.testing.expect(settings_mod.readAbsolute(allocator, bare).isDefault());
    const typo = try host.project.resolve(allocator, "assets/sounds/typo.wav");
    defer allocator.free(typo);
    try std.testing.expect(settings_mod.readAbsolute(allocator, typo).isDefault());
}

test "a sidecar that is not an object, or not JSON at all, is refused" {
    _ = try parseFails("[1, 2]", error.InvalidJson);
    _ = try parseFails("mipmaps: false", error.InvalidJson);
}

test "sidecarPath and assetOfSidecar are inverses" {
    const path = try settings_mod.sidecarPath(allocator, "assets/textures/crate.png");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("assets/textures/crate.png.import.json", path);
    try std.testing.expect(settings_mod.isSidecar(path));
    try std.testing.expectEqualStrings("assets/textures/crate.png", settings_mod.assetOfSidecar(path).?);
    try std.testing.expect(settings_mod.assetOfSidecar("assets/textures/crate.png") == null);
}

/// A sheet of `columns` x `rows` opaque cells, each `cell` pixels square, with
/// a `gutter`-pixel fully transparent margin around and between them.
fn sheetPng(columns: u32, rows: u32, cell: u32, gutter: u32) ![]u8 {
    const width = columns * cell + (columns + 1) * gutter;
    const height = rows * cell + (rows + 1) * gutter;
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (0..rows) |row| {
        for (0..columns) |column| {
            const x0 = gutter + column * (cell + gutter);
            const y0 = gutter + row * (cell + gutter);
            for (0..cell) |dy| {
                for (0..cell) |dx| {
                    const index = ((y0 + dy) * width + (x0 + dx)) * 4;
                    pixels[index + 0] = 200;
                    pixels[index + 1] = 60;
                    pixels[index + 2] = 40;
                    pixels[index + 3] = 255;
                }
            }
        }
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

fn decoded(bytes: []const u8) !png.Image {
    return png.decode(allocator, bytes);
}

test "detectGrid finds a 4x2 sheet cut by transparent gutters" {
    const bytes = try sheetPng(4, 2, 16, 2);
    defer allocator.free(bytes);
    var image = try decoded(bytes);
    defer image.deinit(allocator);

    const grid = settings_mod.detectGrid(&image).?;
    try std.testing.expectEqual(@as(u32, 4), grid.columns);
    try std.testing.expectEqual(@as(u32, 2), grid.rows);
}

test "detectGrid says nothing about a picture with no gutters" {
    // One opaque square: one run on each axis, so 1 x 1, which is not a sheet.
    const bytes = try sheetPng(1, 1, 32, 0);
    defer allocator.free(bytes);
    var image = try decoded(bytes);
    defer image.deinit(allocator);
    try std.testing.expect(settings_mod.detectGrid(&image) == null);
}

test "detectGrid refuses cells of unequal size rather than guessing" {
    // Two columns of different widths: a picture with holes in it, not a grid.
    const width: u32 = 20;
    const height: u32 = 8;
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (0..height) |row| {
        for (0..width) |column| {
            const inside = (column < 4) or (column >= 8 and column < 18);
            if (!inside) continue;
            const index = (row * width + column) * 4;
            pixels[index + 3] = 255;
        }
    }
    const bytes = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(bytes);
    var image = try decoded(bytes);
    defer image.deinit(allocator);
    try std.testing.expect(settings_mod.detectGrid(&image) == null);
}

test "Settings.sheetGrid: explicit wins, auto needs the pixels" {
    const explicit = Settings{ .sprite_sheet = .{ .grid = .{ .columns = 3, .rows = 1 } } };
    try std.testing.expectEqual(@as(u32, 3), explicit.sheetGrid(null).?.columns);

    const auto = Settings{ .sprite_sheet = .auto };
    try std.testing.expect(auto.sheetGrid(null) == null);

    const bytes = try sheetPng(3, 1, 8, 1);
    defer allocator.free(bytes);
    var image = try decoded(bytes);
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), auto.sheetGrid(&image).?.columns);

    const none = Settings{};
    try std.testing.expect(none.sheetGrid(&image) == null);
}

test "the exported schema is valid JSON and names every field" {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, settings_mod.schema_json, .{});
    defer parsed.deinit();
    const properties = parsed.value.object.get("properties").?.object;
    inline for (@typeInfo(Settings).@"struct".field_names) |name| {
        if (properties.get(name) == null) {
            std.debug.print("import-settings schema is missing \"{s}\"\n", .{name});
            return error.SchemaFieldMissing;
        }
    }
}

// ─── `zigame check` (docs/ASSETS.md → "Import settings") ─────────────────────

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,

    fn init() !Sandbox {
        var host: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .project = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(std.testing.io, &host.buffer);
        host.project = try project_mod.Project.createWithOptions(allocator, host.buffer[0..length], "empty", "CheckTest", .{ .git = false });
        return host;
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

/// The diagnostics `zigame check` produces for `host`.
fn checkProject(host: *Sandbox) ![]validate.Diagnostic {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &host.project, &registry);
}

fn hasDiagnostic(diagnostics: []const validate.Diagnostic, path: []const u8, needle: []const u8) bool {
    for (diagnostics) |diagnostic| {
        const at = diagnostic.path orelse continue;
        if (!std.mem.eql(u8, at, path)) continue;
        if (std.mem.indexOf(u8, diagnostic.message, needle) != null) return true;
    }
    return false;
}

test "check reports a sidecar that does not parse, and one with no asset" {
    var host = try Sandbox.init();
    defer host.deinit();

    // Good: parses, and its asset is there.
    try host.project.writeFile("assets/textures/tile.png", "not really a png, but check only reads sidecars here");
    try host.project.writeFile("assets/textures/tile.png.import.json", "{\"mipmaps\": false}\n");
    // Bad: a misspelt key.
    try host.project.writeFile("assets/textures/typo.png", "x");
    try host.project.writeFile("assets/textures/typo.png.import.json", "{\"mipmap\": false}\n");
    // Orphan: settings for a file that is gone.
    try host.project.writeFile("assets/textures/gone.png.import.json", "{\"mipmaps\": false}\n");

    const diagnostics = try checkProject(&host);
    defer validate.freeDiagnostics(allocator, diagnostics);

    try std.testing.expect(hasDiagnostic(diagnostics, "assets/textures/typo.png.import.json", "mipmap"));
    try std.testing.expect(hasDiagnostic(diagnostics, "assets/textures/gone.png.import.json", "no assets/textures/gone.png"));
    // The good one says nothing at all.
    for (diagnostics) |diagnostic| {
        const at = diagnostic.path orelse continue;
        try std.testing.expect(!std.mem.eql(u8, at, "assets/textures/tile.png.import.json"));
    }
}

test "check names a #Node selector that a merged model no longer has, as the renderer would draw it" {
    var host = try Sandbox.init();
    defer host.deinit();
    const two = try @import("fixtures.zig").twoNodeGltf(allocator);
    defer allocator.free(two);
    try host.project.writeFile("assets/models/pair.gltf", two);
    try host.project.writeFile("scenes/main.json",
        \\{"zigame_scene":1,"entities":[{"id":1,"name":"Left","components":{"Transform":{},"MeshRenderer":{"mesh":"assets/models/pair.gltf#Left"}}}]}
    );

    // Unmerged, `#Left` is a node of the file: nothing to say about the model.
    const before = try checkProject(&host);
    defer validate.freeDiagnostics(allocator, before);
    for (before) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "pair.gltf") == null) continue;
        std.debug.print("unexpected: {s}\n", .{diagnostic.message});
        return error.UnexpectedDiagnostic;
    }

    // Merged, the file is one mesh and draws nothing for `#Left` — so check
    // says so, and says why.
    try host.project.writeFile("assets/models/pair.gltf.import.json", "{\"merge\": true}\n");
    const after = try checkProject(&host);
    defer validate.freeDiagnostics(allocator, after);
    try std.testing.expect(hasDiagnostic(after, "scenes/main.json", "no node named \"Left\""));
    try std.testing.expect(hasDiagnostic(after, "scenes/main.json", "merge"));
}

test "a project with no sidecars produces no sidecar diagnostics" {
    var host = try Sandbox.init();
    defer host.deinit();
    const diagnostics = try checkProject(&host);
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| {
        const at = diagnostic.path orelse continue;
        try std.testing.expect(!settings_mod.isSidecar(at));
    }
}

test "a sidecar's large scale reads back as the engine wrote it" {
    // std.json writes the f32 2^63 as a long run of digits and reads those
    // back as a `number_string`, which `scale` refused as "not a number" —
    // the engine could not read its own sidecar (found by the fuzz harness).
    const settings = try parseOk("{\"scale\":9223372036854775807}");
    const text = (try settings_mod.encode(allocator, settings)).?;
    defer allocator.free(text);
    const again = try parseOk(text);
    try std.testing.expectEqual(settings.scale, again.scale);
}
