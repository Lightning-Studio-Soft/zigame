//! Bringing a file that lives anywhere into the project's `assets/` folder
//! (docs/ASSETS.md): what kind of asset it is, whether its bytes are actually
//! that kind, where it lands, and whether the project already has it.
//!
//! Core layer — no GPU, no C dependencies. Everything the `import_asset` op
//! does *to files* is here; what it does to the *world* (spawning the sprite,
//! the model or the audio source) stays in `ops/ops.zig`, because only the
//! session owns a World.
//!
//! Three rules this file exists to enforce:
//!
//! 1. **Kind by extension, truth by content.** `classify` reads the extension,
//!    `inspect` reads the bytes: a `.png` that is not a PNG is refused at
//!    import instead of failing silently in the renderer six frames later.
//! 2. **The same file is imported once.** `place` hashes the bytes (SHA-256)
//!    and walks `assets/` for a file of the same size and hash; a match returns
//!    the path that is already there and copies nothing. Two drops of the same
//!    crate are one file with two users, not `crate.glb` and `crate_2.glb`.
//! 3. **A name never overwrites.** When the name is taken by *different* bytes
//!    the copy becomes `crate_2.glb`, `crate_3.glb`, and so on.
//!
//! Units: glTF is metres by the spec, but a good deal of the world exports
//! centimetres (every Khronos sample, most game DCC pipelines) or millimetres
//! (CAD). `Info.unit_scale` reads the model's own bounds and picks the unit
//! that makes it a plausible object — see `unitScaleFor` — and the importer
//! says which it assumed, so a 170 cm character arrives 1.7 m tall instead of
//! filling the sky and a 1 700 mm one does the same.
const std = @import("std");
const jpeg = @import("../image/jpeg.zig");
const picture = @import("../image/picture.zig");
const gltf = @import("gltf.zig");
const project_mod = @import("../project/project.zig");
const asset_path = @import("asset_path.zig");
const import_settings = @import("import_settings.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");
const hdr = @import("../image/hdr.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// What an imported file becomes in the project.
pub const Kind = enum {
    /// A picture: a `Sprite`, or the base colour of a surface.
    texture,
    /// A glTF/GLB mesh: a `MeshRenderer`.
    model,
    /// A WAV or OGG clip: an `AudioSource`.
    sound,
    /// A TTF/OTF face: a project font a `Label` can name.
    font,
    /// A Radiance `.hdr` panorama: the scene's sky (`Environment.hdri`,
    /// docs/RENDERING.md → "Environment"). Its own kind rather than a
    /// texture: a material reads PNG and JPEG only, so a "texture" that no
    /// surface could wear would be a promise the renderer breaks.
    hdri,

    /// Directory under `assets/` this kind is copied into.
    pub fn directory(self: Kind) []const u8 {
        return switch (self) {
            .texture => "textures",
            .model => "models",
            .sound => "sounds",
            .font => "fonts",
            .hdri => "skies",
        };
    }
};

/// What the caller asked for: a kind, or `auto` (decide from the extension).
pub const KindChoice = enum { auto, texture, model, sound, font, hdri };

/// Every extension the importer takes, for a sentence that lists them. The one
/// place they are written, so a door never names fewer than another takes.
pub const extensions_text = ".png .jpg .glb .gltf .fbx .obj .wav .ogg .ttf .otf .hdr";

/// The container an extension names.
pub const Format = enum {
    png,
    jpeg,
    gltf,
    glb,
    wav,
    ogg,
    ttf,
    otf,
    /// Radiance RGBE (`image/hdr.zig`).
    hdr,

    pub fn kind(self: Format) Kind {
        return switch (self) {
            .png, .jpeg => .texture,
            .gltf, .glb => .model,
            .wav, .ogg => .sound,
            .ttf, .otf => .font,
            .hdr => .hdri,
        };
    }
};

/// Largest file the importer reads in one go (the glTF limit, which is the
/// biggest thing anyone drops).
pub const max_asset_bytes: usize = gltf.max_file_bytes;

/// Bounds above this many units are not a prop, a vehicle or a building at
/// metre scale — they are a smaller unit. 100 is comfortably past any object
/// anyone drops onto a scene and comfortably under a centimetre-authored one
/// (a 1.5 m character in centimetres measures 150).
pub const metre_threshold: f32 = 100.0;

/// Bounds above this are millimetres rather than centimetres (a 1.5 m
/// character in millimetres measures 1 500).
pub const centimetre_threshold: f32 = 1000.0;

/// The scale a centimetre-authored model is brought back by.
pub const centimetre_scale: f32 = 0.01;

/// The scale a millimetre-authored model is brought back by.
pub const millimetre_scale: f32 = 0.001;

/// The uniform scale that brings a model of this size to metres.
///
/// The rule is a ladder rather than one threshold because the two units that
/// actually turn up are centimetres and millimetres, and treating a 140-unit
/// Khronos sample as millimetres would deliver a 14 cm fox — technically
/// "scaled", visibly wrong.
pub fn unitScaleFor(largest_extent: f32) f32 {
    if (!std.math.isFinite(largest_extent)) return 1;
    if (largest_extent > centimetre_threshold) return millimetre_scale;
    if (largest_extent > metre_threshold) return centimetre_scale;
    return 1;
}

/// The unit `unitScaleFor` decided on, for the message the importer prints.
pub fn unitNameFor(scale: f32) []const u8 {
    if (scale == millimetre_scale) return "millimetres";
    if (scale == centimetre_scale) return "centimetres";
    return "metres";
}

/// Longest asset name (without its directory) the importer will write.
pub const max_name_len: usize = 96;

/// Suffixes tried when a name is taken: `crate_2` … `crate_<max_name_attempts>`.
pub const max_name_attempts: u32 = 999;

/// Why `inspectDiag` refused a file, in words.
pub const Diag = gltf.Diag;

pub const InspectError = error{
    /// The bytes are not the format the extension claims, or the engine does
    /// not read them; `Diag` says which.
    InvalidAsset,
    OutOfMemory,
};

pub const PlaceError = error{
    /// The destination could not be written (see the log).
    WriteFailed,
    /// The project was opened read-only (a packaged game).
    ReadOnlyProject,
    OutOfMemory,
};

pub const ReadError = error{
    /// The source file does not exist or could not be read.
    SourceUnreadable,
    /// The source file is larger than `max_asset_bytes`.
    TooLarge,
    OutOfMemory,
};

/// What `inspect` learned about the bytes. Fields not meaningful for the kind
/// stay at their defaults, so a caller can print the whole struct.
pub const Info = struct {
    kind: Kind,
    format: Format,
    /// Textures.
    width: u32 = 0,
    height: u32 = 0,
    /// Models.
    primitives: u32 = 0,
    triangles: u32 = 0,
    /// Axis-aligned bounds of every primitive, in the file's own units.
    min: [3]f32 = .{ 0, 0, 0 },
    max: [3]f32 = .{ 0, 0, 0 },
    /// Uniform scale that brings the model to metres (`unitScaleFor`): 1 when
    /// the file already is, 0.01 for centimetres, 0.001 for millimetres.
    unit_scale: f32 = 1,
    /// What the model asks for that the engine leaves out, a line each.
    notes: gltf.Notes = .{},

    /// Size of the model along each axis in the file's own units.
    pub fn extent(self: Info) [3]f32 {
        return .{ self.max[0] - self.min[0], self.max[1] - self.min[1], self.max[2] - self.min[2] };
    }

    /// The largest of the three extents — what the millimetre rule measures.
    pub fn largestExtent(self: Info) f32 {
        const size = self.extent();
        return @max(size[0], @max(size[1], size[2]));
    }

    /// This model's measurements once its import sidecar's model keys are
    /// applied (docs/ASSETS.md → "Import settings"): the bounds through the
    /// same root matrix `gltf.Model.applyImport` composes onto every
    /// primitive (exact, because its rotation is a quarter turn), and the unit
    /// ladder re-run on what will actually be drawn.
    ///
    /// **A sidecar `scale` is the unit decision**, so the ladder stands down
    /// (`unit_scale` 1) rather than shrinking the entity a second time: a
    /// centimetre model someone already brought to metres through its sidecar
    /// must not arrive a hundred times smaller on the next drop. `up_axis` and
    /// `merge` are not units and leave the ladder running.
    pub fn withImport(self: Info, options: gltf.ImportOptions) Info {
        if (self.kind != .model or options.isNone()) return self;
        const box = (gltf.Bounds{ .min = self.min, .max = self.max }).transformed(options.rootMatrix());
        var out = self;
        out.min = box.min;
        out.max = box.max;
        out.unit_scale = if (options.scale != 1) 1 else unitScaleFor(out.largestExtent());
        return out;
    }
};

/// Where a file landed.
pub const Placement = struct {
    /// Project-relative, forward slashes: `assets/models/crate.glb`. Owned by
    /// the caller.
    path: []u8,
    /// True when the project already held these exact bytes: nothing was
    /// copied and `path` is the file that was already there.
    deduplicated: bool,
};

/// The format `path`'s extension names, or null.
pub fn formatOf(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0) return null;
    const table = [_]struct { ext: []const u8, format: Format }{
        .{ .ext = ".png", .format = .png },
        .{ .ext = ".jpg", .format = .jpeg },
        .{ .ext = ".jpeg", .format = .jpeg },
        .{ .ext = ".gltf", .format = .gltf },
        .{ .ext = ".glb", .format = .glb },
        .{ .ext = ".wav", .format = .wav },
        .{ .ext = ".ogg", .format = .ogg },
        .{ .ext = ".ttf", .format = .ttf },
        .{ .ext = ".ttc", .format = .ttf },
        .{ .ext = ".otf", .format = .otf },
        .{ .ext = ".hdr", .format = .hdr },
    };
    for (table) |row| {
        if (std.ascii.eqlIgnoreCase(ext, row.ext)) return row.format;
    }
    return null;
}

/// The kind `path`'s extension names, or null when the engine does not know it.
pub fn classify(path: []const u8) ?Kind {
    const format = formatOf(path) orelse return null;
    return format.kind();
}

/// The kind an `import_asset` request resolves to: the one it asked for, or the
/// extension's. Null when `auto` met an extension the engine does not know.
pub fn resolveKind(choice: KindChoice, path: []const u8) ?Kind {
    return switch (choice) {
        .auto => classify(path),
        .texture => .texture,
        .model => .model,
        .sound => .sound,
        .font => .font,
        .hdri => .hdri,
    };
}

/// Read a file the user is importing. Absolute or relative to the process's
/// working directory — an import source deliberately lives *outside* the
/// project, so none of `asset_path`'s rules apply to it. Caller frees.
pub fn readSource(allocator: Allocator, source_path: []const u8) ReadError![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), source_path, allocator, .limited(max_asset_bytes)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooLarge,
        else => error.SourceUnreadable,
    };
}

/// Check that `bytes` really are `kind`, and report what is in them.
///
/// `source_path` is the file the bytes came from: a `.gltf` with external
/// buffers or images resolves them relative to it, so a two-file glTF is
/// validated the same way the renderer will load it. Pass the path the bytes
/// were read from, not the destination.
pub fn inspect(allocator: Allocator, kind: Kind, source_path: []const u8, bytes: []const u8) InspectError!Info {
    return inspectDiag(allocator, kind, source_path, bytes, null);
}

/// `inspect`, and why a file was refused in `diag`, for the import's error
/// line: a glTF's own words, such as `buffers[0]: uri "../x.bin" climbs out
/// of the model's folder` (docs/ASSETS.md -> "External files"), or a
/// picture's, such as `a CMYK JPEG, made for print; save it as RGB`.
pub fn inspectDiag(allocator: Allocator, kind: Kind, source_path: []const u8, bytes: []const u8, diag: ?*Diag) InspectError!Info {
    const format = formatOf(source_path) orelse defaultFormat(kind);
    if (format.kind() != kind) return error.InvalidAsset;
    return switch (kind) {
        .texture => inspectTexture(allocator, bytes, diag),
        .model => inspectModel(allocator, format, source_path, bytes, diag),
        .sound => inspectSound(format, bytes),
        .font => inspectFont(format, bytes),
        .hdri => inspectHdri(allocator, bytes),
    };
}

/// The format assumed for a file with no extension, given the kind the caller
/// insisted on. Always the one the engine can actually decode.
fn defaultFormat(kind: Kind) Format {
    return switch (kind) {
        .texture => .png,
        .model => .glb,
        .sound => .wav,
        .font => .ttf,
        .hdri => .hdr,
    };
}

/// What to say about a photo that asks to be shown turned, or null. A phone
/// stores the picture as its sensor read it and leaves the turn in the EXIF
/// data; the engine shows the pixels as stored, as glTF requires.
pub fn turnNote(bytes: []const u8) ?[]const u8 {
    if (!jpeg.isJpeg(bytes) or jpeg.orientation(bytes) == 1) return null;
    return "its EXIF data asks for a turn, and the engine shows the pixels as stored: if it looks turned, save it again from an image editor";
}

/// The bytes decide between PNG and JPEG, whatever the extension says, as they
/// do for the renderer (`image/picture.zig`).
fn inspectTexture(allocator: Allocator, bytes: []const u8, diag: ?*Diag) InspectError!Info {
    var image = picture.decode(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (diag) |out| out.set("{s}", .{picture.explain(bytes, err)});
            return error.InvalidAsset;
        },
    };
    defer image.deinit(allocator);
    // It decoded, so it is one of the two.
    const format: Format = switch (picture.formatOf(bytes).?) {
        .png => .png,
        .jpeg => .jpeg,
    };
    return .{ .kind = .texture, .format = format, .width = image.width, .height = image.height };
}

fn inspectModel(allocator: Allocator, format: Format, source_path: []const u8, bytes: []const u8, out_diag: ?*gltf.Diag) InspectError!Info {
    // External buffers and images are relative to the file the bytes came
    // from, which is exactly what a two-file `.gltf` needs and what the
    // renderer will do once the pair has been copied in. The loader holds
    // every URI to the model's own folder (`gltf.externalPath`) before this
    // resolver reads anything, so a model naming `../` is refused here — and
    // never reaches `placeDependencies`, which would copy what it names.
    var file_resolver = gltf.FileResolver{ .dir = std.fs.path.dirname(source_path) orelse "." };
    var local_diag = gltf.Diag{};
    const diag = out_diag orelse &local_diag;
    var model = gltf.parse(allocator, bytes, file_resolver.resolver(), diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAsset,
    };
    defer model.deinit();
    return modelInfo(format, &model);
}

/// What `inspect` reports about a parsed model: its primitives, triangles and
/// bounds — the node's world transform applied the way the renderer applies
/// it (`gltf.placePoint`), so the bounds are those of what will be drawn — and
/// the unit the ladder reads it in. For a caller that parsed the model itself
/// (a kit's model reads its textures out of the archive, `import_kit.zig`).
pub fn modelInfo(format: Format, model: *const gltf.Model) Info {
    const box = model.bounds() orelse gltf.Bounds{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } };
    var info = Info{
        .kind = .model,
        .format = format,
        .primitives = @intCast(model.primitives.len),
        .triangles = @intCast(model.triangleCount()),
        .min = box.min,
        .max = box.max,
        .notes = model.notes,
    };
    info.unit_scale = unitScaleFor(info.largestExtent());
    return info;
}

/// `inspect` for a model already in the project, with its sidecar applied:
/// the bounds and unit decision of the model as the engine will LOAD it. What
/// a thumbnail frames and a second drop of the same file stands on.
pub fn inspectInProject(allocator: Allocator, project: *const project_mod.Project, asset: []const u8) !Info {
    const bytes = try project.readFile(allocator, asset, max_asset_bytes);
    defer allocator.free(bytes);
    const absolute = try project.resolve(allocator, asset);
    defer allocator.free(absolute);
    const info = try inspect(allocator, .model, absolute, bytes);
    return info.withImport(import_settings.read(allocator, project, asset).modelImport());
}

fn inspectSound(format: Format, bytes: []const u8) InspectError!Info {
    switch (format) {
        .wav => {
            if (bytes.len < 12) return error.InvalidAsset;
            if (!std.mem.eql(u8, bytes[0..4], "RIFF")) return error.InvalidAsset;
            if (!std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidAsset;
        },
        .ogg => {
            if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "OggS")) return error.InvalidAsset;
        },
        else => return error.InvalidAsset,
    }
    return .{ .kind = .sound, .format = format };
}

/// A panorama is read to the end (at a few dozen texels wide, so every
/// scanline is decoded and a broken one is caught, and the output stays
/// small): a `.hdr` that is not one is refused here, not by a sky that
/// silently falls back to the gradient.
fn inspectHdri(allocator: Allocator, bytes: []const u8) InspectError!Info {
    const header = hdr.parseHeader(bytes) catch return error.InvalidAsset;
    var image = hdr.decode(allocator, bytes, .{ .max_output_width = 64 }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAsset,
    };
    image.deinit(allocator);
    return .{ .kind = .hdri, .format = .hdr, .width = header.width, .height = header.height };
}

fn inspectFont(format: Format, bytes: []const u8) InspectError!Info {
    if (bytes.len < 4) return error.InvalidAsset;
    const tag = bytes[0..4];
    // TrueType outlines: 0x00010000 or "true" (Apple) or "ttcf" (a collection);
    // CFF outlines: "OTTO".
    const truetype = std.mem.eql(u8, tag, &.{ 0x00, 0x01, 0x00, 0x00 }) or
        std.mem.eql(u8, tag, "true") or
        std.mem.eql(u8, tag, "ttcf");
    const opentype = std.mem.eql(u8, tag, "OTTO");
    if (!truetype and !opentype) return error.InvalidAsset;
    return .{ .kind = .font, .format = format };
}

/// Copy `bytes` into `assets/<kind>/`, deduplicated by content.
///
/// `preferred_name` is the file name to aim for (usually the source's
/// basename); its extension is kept as written, lower-cased. When the project
/// already holds a byte-identical file anywhere under `assets/`, that path is
/// returned and nothing is written.
pub fn place(
    allocator: Allocator,
    project: *const project_mod.Project,
    kind: Kind,
    preferred_name: []const u8,
    bytes: []const u8,
) PlaceError!Placement {
    if (try findIdentical(allocator, project, bytes)) |existing| {
        return .{ .path = existing, .deduplicated = true };
    }

    var stem_buffer: [max_name_len]u8 = undefined;
    var ext_buffer: [16]u8 = undefined;
    const stem = sanitizeStem(&stem_buffer, preferred_name);
    const ext = lowerExtension(&ext_buffer, preferred_name);

    var attempt: u32 = 1;
    while (attempt <= max_name_attempts) : (attempt += 1) {
        const candidate = try candidatePath(allocator, kind, stem, ext, attempt);
        errdefer allocator.free(candidate);
        if (project.exists(candidate)) {
            allocator.free(candidate);
            continue;
        }
        project.writeFile(candidate, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadOnlyProject => return error.ReadOnlyProject,
            else => return error.WriteFailed,
        };
        return .{ .path = candidate, .deduplicated = false };
    }
    return error.WriteFailed;
}

/// What `placeDependencies` brought in.
pub const Dependencies = struct {
    /// Files copied next to the model.
    copied: u32 = 0,
    /// Files the model names that are not next to the source (it will draw
    /// untextured, or not at all).
    missing: u32 = 0,
};

/// Copy the external files a `.gltf` needs (its `.bin` buffers and its image
/// files) into the project, **next to the copy of the model**, keeping the
/// relative name the file itself uses so the references still resolve.
///
/// Nothing here is deduplicated or renamed: a dependency's path is written
/// inside the model, so changing it would break the file. An existing
/// destination is left alone.
///
/// Every path comes from `Model.dependencies`, which the loader built with
/// `gltf.externalPath`: decoded once, inside the model's folder. It is used
/// as it is — decoding it again would read `%252e%252e/x` as `../x`.
pub fn placeDependencies(
    allocator: Allocator,
    project: *const project_mod.Project,
    source_path: []const u8,
    placed_path: []const u8,
    bytes: []const u8,
) PlaceError!Dependencies {
    var file_resolver = FileResolverOf(source_path);
    var diag = gltf.Diag{};
    var model = gltf.parse(allocator, bytes, file_resolver.resolver(), &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `inspect` already refused a model that does not parse.
        else => return .{},
    };
    defer model.deinit();
    if (model.dependencies.len == 0) return .{};

    const source_dir = std.fs.path.dirname(source_path) orelse ".";
    const destination_dir = std.fs.path.dirnamePosix(placed_path) orelse asset_path.assets_dir;

    var brought = Dependencies{};
    for (model.dependencies) |dependency| {
        // `externalPath` already refused anything that climbs out; this is
        // the second lock on the same door, for a model parsed some other way.
        if (asset_path.escapesProject(dependency)) {
            brought.missing += 1;
            continue;
        }
        const from = std.fs.path.join(allocator, &.{ source_dir, dependency }) catch return error.OutOfMemory;
        defer allocator.free(from);
        const into = std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination_dir, dependency }) catch return error.OutOfMemory;
        defer allocator.free(into);
        if (project.exists(into)) continue;
        const contents = std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), from, allocator, .limited(max_asset_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                brought.missing += 1;
                continue;
            },
        };
        defer allocator.free(contents);
        project.writeFile(into, contents) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadOnlyProject => return error.ReadOnlyProject,
            else => {
                brought.missing += 1;
                continue;
            },
        };
        brought.copied += 1;
    }
    return brought;
}

fn FileResolverOf(source_path: []const u8) gltf.FileResolver {
    return .{ .dir = std.fs.path.dirname(source_path) orelse "." };
}

/// `assets/<dir>/<stem>.<ext>` for attempt 1, `<stem>_2.<ext>` for attempt 2, …
fn candidatePath(allocator: Allocator, kind: Kind, stem: []const u8, ext: []const u8, attempt: u32) error{OutOfMemory}![]u8 {
    if (attempt == 1) {
        return std.fmt.allocPrint(allocator, "{s}/{s}/{s}{s}", .{ asset_path.assets_dir, kind.directory(), stem, ext });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}/{s}_{d}{s}", .{ asset_path.assets_dir, kind.directory(), stem, attempt, ext });
}

/// The project-relative path of a file under `assets/` whose bytes are exactly
/// `bytes`, or null. Caller frees the result. Not in a folder that begins with
/// a dot: a repository inside `assets/` keeps large files whole in its `.git`.
pub fn findIdentical(allocator: Allocator, project: *const project_mod.Project, bytes: []const u8) error{OutOfMemory}!?[]u8 {
    const io = blocking_io.io();
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});

    const assets_root = project.resolve(allocator, asset_path.assets_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A constant relative name never leaves the root.
        error.PathEscapesProject => unreachable,
    };
    defer allocator.free(assets_root);

    var dir = std.Io.Dir.cwd().openDir(io, assets_root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var walker = dir.walkSelectively(allocator) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);

    // Running out of memory is reported, not read as "no duplicate": that
    // answer would copy the same bytes in a second time.
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind == .directory and entry.basename[0] != '.') walker.enter(io, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        if (entry.kind != .file) continue;
        // A sidecar never has the same bytes as its asset, and skipping it
        // keeps a big walk cheap.
        if (std.mem.endsWith(u8, entry.basename, sidecar_suffix)) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        if (stat.size != bytes.len) continue;
        const contents = entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(max_asset_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer allocator.free(contents);
        var other: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(contents, &other, .{});
        if (!std.mem.eql(u8, &digest, &other)) continue;
        return try projectRelative(allocator, entry.path);
    }
    return null;
}

/// The suffix of an import-settings sidecar (`crate.png.import.json`); named
/// here so the dedupe walk can skip them without importing the settings module.
pub const sidecar_suffix = ".import.json";

/// `assets/` + a walker path, with forward slashes.
fn projectRelative(allocator: Allocator, walked: []const u8) error{OutOfMemory}![]u8 {
    const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ asset_path.assets_dir, walked });
    for (joined) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return joined;
}

/// The file name without its extension, reduced to `A-Z a-z 0-9 . - _`, cut to
/// `max_name_len`. An empty or all-punctuation name becomes `asset`.
pub fn sanitizeStem(buffer: *[max_name_len]u8, file_name: []const u8) []const u8 {
    const base = std.fs.path.basename(file_name);
    const ext = std.fs.path.extension(base);
    const stem = base[0 .. base.len - ext.len];

    var length: usize = 0;
    var last_was_underscore = false;
    for (stem) |byte| {
        if (length == buffer.len) break;
        const keep = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (keep) {
            buffer[length] = byte;
            length += 1;
            last_was_underscore = byte == '_';
            continue;
        }
        // Runs of separators collapse: "my  crate!!" is `my_crate`, not
        // `my__crate__`.
        if (last_was_underscore) continue;
        buffer[length] = '_';
        length += 1;
        last_was_underscore = true;
    }
    while (length > 0 and (buffer[length - 1] == '_' or buffer[length - 1] == '.')) length -= 1;
    // A leading dot would make the copy a hidden file, and a leading separator
    // reads as an accident; both come off. `.png` (a dot-file, which
    // `std.fs.path.extension` says has no extension) becomes `png`.
    var start: usize = 0;
    while (start < length and (buffer[start] == '.' or buffer[start] == '_' or buffer[start] == '-')) start += 1;
    if (start > 0) {
        std.mem.copyForwards(u8, buffer[0 .. length - start], buffer[start..length]);
        length -= start;
    }
    if (length == 0) {
        const fallback = "asset";
        @memcpy(buffer[0..fallback.len], fallback);
        return buffer[0..fallback.len];
    }
    return buffer[0..length];
}

/// The extension of `file_name`, lower-cased, including the dot (empty when
/// there is none).
pub fn lowerExtension(buffer: *[16]u8, file_name: []const u8) []const u8 {
    const ext = std.fs.path.extension(file_name);
    if (ext.len == 0 or ext.len > buffer.len) return "";
    for (ext, 0..) |byte, index| buffer[index] = std.ascii.toLower(byte);
    return buffer[0..ext.len];
}

/// The entity name an imported file suggests: the sanitized stem with its first
/// letter upper-cased (`crate.glb` is a `Crate`). Written into `buffer`.
pub fn suggestedEntityName(buffer: *[max_name_len]u8, file_name: []const u8) []const u8 {
    const stem = sanitizeStem(buffer, file_name);
    if (stem.len > 0) buffer[0] = std.ascii.toUpper(buffer[0]);
    return buffer[0..stem.len];
}

test {
    _ = @import("import_tests.zig");
    // Every allocation of the core-tier asset code, failed one at a time.
    _ = @import("out_of_memory_tests.zig");
}
