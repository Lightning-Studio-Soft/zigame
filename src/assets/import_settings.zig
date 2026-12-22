//! `assets/<file>.import.json` — how one asset file is read (docs/ASSETS.md →
//! "Import settings").
//!
//! A sidecar is **optional and sparse**: it exists only when something differs
//! from the engine's default, and it holds only the keys that differ. An asset
//! with no sidecar behaves exactly as it did before this file existed, which is
//! what makes adding the feature invisible to every project already on disk.
//!
//! Core layer: parsing, encoding, validation and the sprite-sheet detector live
//! here with no GPU and no C dependencies. `assets/cache.zig` reads a sidecar
//! when it loads the asset it belongs to; `project/validate.zig` (`zigame
//! check`) validates every sidecar in the project; `schema/schema.zig` exports
//! the JSON Schema below so an editor and an agent see the same field list.
//!
//! ```json
//! {
//!   "color_space": "linear",
//!   "filter": "nearest",
//!   "mipmaps": false,
//!   "compress": false,
//!   "sprite_sheet": { "columns": 4, "rows": 2 },
//!   "scale": 0.001,
//!   "up_axis": "z",
//!   "merge": true,
//!   "loop_start": 1.5,
//!   "loop_end": 8.0,
//!   "normalize": true
//! }
//! ```
const std = @import("std");
const png = @import("../image/png.zig");
const gltf = @import("gltf.zig");
const project_mod = @import("../project/project.zig");
const formats = @import("../project/formats.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.assets);

/// The suffix appended to an asset path to name its sidecar.
pub const suffix = ".import.json";

/// Largest sidecar the engine reads.
pub const max_bytes: usize = 64 * 1024;

/// How the hardware should read the file's bytes.
pub const ColorSpace = enum {
    /// Let the slot decide, which is the engine's rule: base colour and
    /// emissive are sRGB, metallic-roughness and normals are linear
    /// (docs/RENDERING.md → "Materials").
    auto,
    /// Force sRGB: authored colour, decoded to linear on sample.
    srgb,
    /// Force linear: raw numbers, sampled exactly as stored.
    linear,
};

/// How the file is sampled.
pub const Filter = enum {
    /// Smooth magnification — the default every material map uses.
    linear,
    /// Crisp pixel art at any scale.
    nearest,
};

/// Which axis the model file calls up.
pub const UpAxis = enum {
    /// glTF's own convention, and the engine's: nothing is rotated.
    y,
    /// Z-up (Blender, most CAD): the model is rotated -90 degrees about X on load.
    z,
};

/// How the file is cut into sprite cells.
pub const SpriteSheet = union(enum) {
    /// Not a sheet: the whole image is one picture.
    none,
    /// Work the grid out from the transparent gutters when the file is loaded
    /// (`detectGrid`).
    auto,
    /// An explicit grid.
    grid: Grid,

    pub const Grid = struct {
        columns: u32,
        rows: u32,
    };
};

/// Largest grid `detectGrid` will report on either axis (a bigger "grid" is
/// noise, not a sheet).
pub const max_sheet_cells: u32 = 256;

/// The longest original's name a sidecar keeps, in bytes.
pub const max_source_name: usize = 128;

/// A file name held by value, since `Settings` owns no memory.
pub const SourceName = struct {
    buffer: [max_source_name]u8 = @splat(0),
    length: u8 = 0,

    /// `name` as a sidecar can hold it: cut to fit between two characters, with
    /// `_` for a byte that is no text.
    pub fn of(name: []const u8) SourceName {
        var out = SourceName{};
        var at: usize = 0;
        while (at < name.len) {
            const size = std.unicode.utf8ByteSequenceLength(name[at]) catch 0;
            const whole = size > 0 and size <= name.len - at and std.unicode.utf8ValidateSlice(name[at..][0..size]) and name[at] >= 0x20;
            const piece: []const u8 = if (whole) name[at..][0..size] else "_";
            if (out.length + piece.len > max_source_name) break;
            @memcpy(out.buffer[out.length..][0..piece.len], piece);
            out.length += @intCast(piece.len);
            at += if (whole) size else 1;
        }
        return out;
    }

    pub fn text(self: *const SourceName) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// The per-file import settings, all defaulted.
pub const Settings = struct {
    // ─── Textures ────────────────────────────────────────────────────────
    color_space: ColorSpace = .auto,
    /// The sampling every *material* use of this file gets. `Sprite.filter` /
    /// `Tilemap.filter` are per-use and override it unless they say `auto`.
    filter: Filter = .linear,
    /// Build the mip chain on import. Off for pixel art and sprite sheets,
    /// where a blended lower level is bleed, not detail.
    mipmaps: bool = true,
    /// Keep a material's picture in the GPU's own blocks, a quarter of the
    /// memory (docs/ASSETS.md → "Compressed textures").
    compress: bool = true,
    sprite_sheet: SpriteSheet = .none,

    // ─── Models ──────────────────────────────────────────────────────────
    /// Uniform scale applied to every primitive when the file loads. 0.001
    /// turns a millimetre export into metres.
    scale: f32 = 1,
    up_axis: UpAxis = .y,
    /// Concatenate every primitive into one mesh (one draw call). The merged
    /// mesh keeps the material of the first primitive that has one.
    merge: bool = false,
    /// Draw levels with fewer triangles as the camera moves away, made when
    /// the file loads (docs/ASSETS.md → "Detail levels").
    detail_levels: bool = true,

    // ─── Sounds ──────────────────────────────────────────────────────────
    /// Seconds into the clip a loop restarts from. 0 is the start.
    loop_start: f32 = 0,
    /// Seconds into the clip a loop jumps back at. 0 means the end of the file.
    loop_end: f32 = 0,
    /// Bring the clip's peak to full scale when it loads.
    normalize: bool = false,

    // ─── A file an import converted ──────────────────────────────────────
    /// The name of the file this one was made from (`crate.fbx`). Written by
    /// the import, read by a person; the engine does nothing with it.
    source: SourceName = .{},
    /// What stands for that file's whole path, which a shared project has no
    /// business holding: importing it again finds this file by it and replaces
    /// it (`converted_import.zig`). 0 for none.
    source_id: u64 = 0,

    /// True when nothing differs from the defaults, i.e. no sidecar is needed.
    pub fn isDefault(self: Settings) bool {
        return std.meta.eql(self, Settings{});
    }

    /// The model keys as the loader takes them (`gltf.Model.applyImport`).
    pub fn modelImport(self: Settings) gltf.ImportOptions {
        return .{ .scale = self.scale, .z_up = self.up_axis == .z, .merge = self.merge };
    }

    /// The rules a value must keep that a type cannot say: a positive, finite
    /// scale; loop points that are finite, not negative, and an end after the
    /// start (or 0 for "the end of the file"). `parse` refuses a file that
    /// breaks them and `write` refuses to write one, so a sidecar the editor
    /// wrote always loads.
    pub fn validate(self: Settings, diag: *Diag) error{InvalidField}!void {
        if (!std.math.isFinite(self.scale) or self.scale <= 0) {
            diag.set("\"scale\" must be a positive number (got {d})", .{self.scale});
            return error.InvalidField;
        }
        inline for (.{ "loop_start", "loop_end" }) |key| {
            const seconds = @field(self, key);
            if (!std.math.isFinite(seconds) or seconds < 0) {
                diag.set("\"{s}\" must be zero or more seconds (got {d})", .{ key, seconds });
                return error.InvalidField;
            }
        }
        if (self.loop_end != 0 and self.loop_end <= self.loop_start) {
            diag.set("\"loop_end\" ({d}) must be after \"loop_start\" ({d}), or 0 for the end of the file", .{ self.loop_end, self.loop_start });
            return error.InvalidField;
        }
        if (self.sprite_sheet == .grid) {
            const grid = self.sprite_sheet.grid;
            if (grid.columns < 1 or grid.rows < 1 or grid.columns > max_sheet_cells or grid.rows > max_sheet_cells) {
                diag.set("\"sprite_sheet\" must be 1 to {d} cells on each side", .{max_sheet_cells});
                return error.InvalidField;
            }
        }
    }

    /// The grid this file is cut into, given its decoded pixels: the explicit
    /// grid, the detected one, or null. `image` may be null when the caller has
    /// not decoded anything (an explicit grid still answers).
    pub fn sheetGrid(self: Settings, image: ?*const png.Image) ?SpriteSheet.Grid {
        return switch (self.sprite_sheet) {
            .none => null,
            .grid => |grid| grid,
            .auto => if (image) |pixels| detectGrid(pixels) else null,
        };
    }
};

/// The settings an asset with no sidecar has.
pub const default: Settings = .{};

pub const ParseError = error{
    /// The file is not JSON, or not a JSON object.
    InvalidJson,
    /// A key or a value is not one the format allows; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// What went wrong, in words a person can act on.
pub const Diag = struct {
    buffer: [192]u8 = undefined,
    length: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// The sidecar path for an asset (`assets/x.png` -> `assets/x.png.import.json`).
/// Caller frees.
pub fn sidecarPath(allocator: Allocator, asset: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ asset, suffix });
}

/// True when `path` names a sidecar rather than an asset.
pub fn isSidecar(path: []const u8) bool {
    return std.mem.endsWith(u8, path, suffix);
}

/// The asset a sidecar path belongs to, or null when it is not a sidecar.
pub fn assetOfSidecar(path: []const u8) ?[]const u8 {
    if (!isSidecar(path)) return null;
    return path[0 .. path.len - suffix.len];
}

/// Parse a sidecar. Unknown keys are an error, not a shrug: a misspelt
/// `mipmap` that silently did nothing is exactly the bug this format exists to
/// avoid.
pub fn parse(allocator: Allocator, json: []const u8, diag: *Diag) ParseError!Settings {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        diag.set("expected a JSON object", .{});
        return error.InvalidJson;
    }
    const document = formats.today(parsed.arena.allocator(), .import_settings, parsed.value) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .import_settings, parsed.value, err)});
        return error.InvalidJson;
    };
    return fromValue(document.object, diag);
}

/// Parse an already-decoded object (the shape `zigame check` and the tests use).
pub fn fromValue(object: std.json.ObjectMap, diag: *Diag) ParseError!Settings {
    var settings = Settings{};
    var entries = object.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "color_space")) {
            settings.color_space = try enumField(ColorSpace, key, value, diag);
        } else if (std.mem.eql(u8, key, "filter")) {
            settings.filter = try enumField(Filter, key, value, diag);
        } else if (std.mem.eql(u8, key, "mipmaps")) {
            settings.mipmaps = try boolField(key, value, diag);
        } else if (std.mem.eql(u8, key, "compress")) {
            settings.compress = try boolField(key, value, diag);
        } else if (std.mem.eql(u8, key, "sprite_sheet")) {
            settings.sprite_sheet = try sheetField(value, diag);
        } else if (std.mem.eql(u8, key, "scale")) {
            settings.scale = try positiveFloatField(key, value, diag);
        } else if (std.mem.eql(u8, key, "up_axis")) {
            settings.up_axis = try enumField(UpAxis, key, value, diag);
        } else if (std.mem.eql(u8, key, "merge")) {
            settings.merge = try boolField(key, value, diag);
        } else if (std.mem.eql(u8, key, "detail_levels")) {
            settings.detail_levels = try boolField(key, value, diag);
        } else if (std.mem.eql(u8, key, "loop_start")) {
            settings.loop_start = try secondsField(key, value, diag);
        } else if (std.mem.eql(u8, key, "loop_end")) {
            settings.loop_end = try secondsField(key, value, diag);
        } else if (std.mem.eql(u8, key, "normalize")) {
            settings.normalize = try boolField(key, value, diag);
        } else if (std.mem.eql(u8, key, "source")) {
            settings.source = try sourceField(value, diag);
        } else if (std.mem.eql(u8, key, "source_id")) {
            settings.source_id = try sourceIdField(value, diag);
        } else {
            diag.set("unknown key \"{s}\" (see docs/ASSETS.md)", .{key});
            return error.InvalidField;
        }
    }
    try settings.validate(diag);
    return settings;
}

fn sourceField(value: std.json.Value, diag: *Diag) ParseError!SourceName {
    const text = if (value == .string) value.string else "";
    const name = SourceName.of(text);
    if (text.len == 0 or !std.mem.eql(u8, name.text(), text) or std.mem.indexOfAny(u8, text, "/\\") != null) {
        diag.set("\"source\" must be the file name of the original, with no folder", .{});
        return error.InvalidField;
    }
    return name;
}

fn sourceIdField(value: std.json.Value, diag: *Diag) ParseError!u64 {
    const text = if (value == .string) value.string else "";
    const id = if (text.len == 16) std.fmt.parseInt(u64, text, 16) catch 0 else 0;
    if (id == 0) {
        diag.set("\"source_id\" must be the 16 hexadecimal digits an import wrote", .{});
        return error.InvalidField;
    }
    return id;
}

fn enumField(comptime Enum: type, key: []const u8, value: std.json.Value, diag: *Diag) ParseError!Enum {
    const text = switch (value) {
        .string => |string| string,
        else => {
            diag.set("\"{s}\" must be a string", .{key});
            return error.InvalidField;
        },
    };
    return std.meta.stringToEnum(Enum, text) orelse {
        diag.set("\"{s}\": \"{s}\" is not one of {s}", .{ key, text, comptime enumList(Enum) });
        return error.InvalidField;
    };
}

/// `"a, b, c"` for an enum's tags, built at comptime for the diagnostics.
fn enumList(comptime Enum: type) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (@typeInfo(Enum).@"enum".field_names, 0..) |name, index| {
            if (index > 0) text = text ++ ", ";
            text = text ++ name;
        }
        return text;
    }
}

fn boolField(key: []const u8, value: std.json.Value, diag: *Diag) ParseError!bool {
    return switch (value) {
        .bool => |flag| flag,
        else => {
            diag.set("\"{s}\" must be true or false", .{key});
            return error.InvalidField;
        },
    };
}

/// A JSON number as an `f64`, or null. `.number_string` is std.json's form of
/// a number past `i64`, which is how it reads back the `9223372036854776000`
/// it writes for a large `scale` (found by the fuzz harness's round trip).
fn numberOf(value: std.json.Value) ?f64 {
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn positiveFloatField(key: []const u8, value: std.json.Value, diag: *Diag) ParseError!f32 {
    const number = numberOf(value) orelse {
        diag.set("\"{s}\" must be a number", .{key});
        return error.InvalidField;
    };
    if (!std.math.isFinite(number) or number <= 0) {
        diag.set("\"{s}\" must be a positive number (got {d})", .{ key, number });
        return error.InvalidField;
    }
    return @floatCast(number);
}

fn secondsField(key: []const u8, value: std.json.Value, diag: *Diag) ParseError!f32 {
    const number = numberOf(value) orelse {
        diag.set("\"{s}\" must be a number of seconds", .{key});
        return error.InvalidField;
    };
    if (!std.math.isFinite(number) or number < 0) {
        diag.set("\"{s}\" must be zero or more seconds (got {d})", .{ key, number });
        return error.InvalidField;
    }
    return @floatCast(number);
}

fn sheetField(value: std.json.Value, diag: *Diag) ParseError!SpriteSheet {
    switch (value) {
        .string => |text| {
            if (std.mem.eql(u8, text, "auto")) return .auto;
            if (std.mem.eql(u8, text, "none")) return .none;
            diag.set("\"sprite_sheet\" as a string must be \"auto\" or \"none\"", .{});
            return error.InvalidField;
        },
        .object => |object| {
            const columns = try gridSide(object, "columns", diag);
            const rows = try gridSide(object, "rows", diag);
            var keys = object.iterator();
            while (keys.next()) |entry| {
                const key = entry.key_ptr.*;
                if (!std.mem.eql(u8, key, "columns") and !std.mem.eql(u8, key, "rows")) {
                    diag.set("\"sprite_sheet\" has no key \"{s}\" (columns, rows)", .{key});
                    return error.InvalidField;
                }
            }
            return .{ .grid = .{ .columns = columns, .rows = rows } };
        },
        else => {
            diag.set("\"sprite_sheet\" must be \"auto\" or {{\"columns\": N, \"rows\": M}}", .{});
            return error.InvalidField;
        },
    }
}

fn gridSide(object: std.json.ObjectMap, key: []const u8, diag: *Diag) ParseError!u32 {
    const value = object.get(key) orelse {
        diag.set("\"sprite_sheet\" needs \"{s}\"", .{key});
        return error.InvalidField;
    };
    const number = numberOf(value) orelse {
        diag.set("\"sprite_sheet.{s}\" must be a number", .{key});
        return error.InvalidField;
    };
    if (number < 1 or number > @as(f64, @floatFromInt(max_sheet_cells)) or @floor(number) != number) {
        diag.set("\"sprite_sheet.{s}\" must be a whole number from 1 to {d}", .{ key, max_sheet_cells });
        return error.InvalidField;
    }
    return @intFromFloat(number);
}

/// Encode the keys that differ from the defaults; null when none do (the
/// sidecar should then not exist at all). Caller frees.
pub fn encode(allocator: Allocator, settings: Settings) error{OutOfMemory}!?[]u8 {
    if (settings.isDefault()) return null;
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    writeJson(&document.writer, settings) catch return error.OutOfMemory;
    return try formats.stamp(allocator, .import_settings, try document.toOwnedSlice());
}

fn writeJson(writer: *std.Io.Writer, settings: Settings) std.json.Stringify.Error!void {
    var out: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try out.beginObject();
    if (settings.color_space != default.color_space) {
        try out.objectField("color_space");
        try out.write(@tagName(settings.color_space));
    }
    if (settings.filter != default.filter) {
        try out.objectField("filter");
        try out.write(@tagName(settings.filter));
    }
    if (settings.mipmaps != default.mipmaps) {
        try out.objectField("mipmaps");
        try out.write(settings.mipmaps);
    }
    if (settings.compress != default.compress) {
        try out.objectField("compress");
        try out.write(settings.compress);
    }
    switch (settings.sprite_sheet) {
        .none => {},
        .auto => {
            try out.objectField("sprite_sheet");
            try out.write("auto");
        },
        .grid => |grid| {
            try out.objectField("sprite_sheet");
            try out.beginObject();
            try out.objectField("columns");
            try out.write(grid.columns);
            try out.objectField("rows");
            try out.write(grid.rows);
            try out.endObject();
        },
    }
    if (settings.scale != default.scale) {
        try out.objectField("scale");
        try out.write(settings.scale);
    }
    if (settings.up_axis != default.up_axis) {
        try out.objectField("up_axis");
        try out.write(@tagName(settings.up_axis));
    }
    if (settings.merge != default.merge) {
        try out.objectField("merge");
        try out.write(settings.merge);
    }
    if (settings.detail_levels != default.detail_levels) {
        try out.objectField("detail_levels");
        try out.write(settings.detail_levels);
    }
    if (settings.loop_start != default.loop_start) {
        try out.objectField("loop_start");
        try out.write(settings.loop_start);
    }
    if (settings.loop_end != default.loop_end) {
        try out.objectField("loop_end");
        try out.write(settings.loop_end);
    }
    if (settings.normalize != default.normalize) {
        try out.objectField("normalize");
        try out.write(settings.normalize);
    }
    if (settings.source.length > 0) {
        try out.objectField("source");
        try out.write(settings.source.text());
    }
    if (settings.source_id != 0) {
        var digits: [16]u8 = undefined;
        try out.objectField("source_id");
        try out.write(std.fmt.bufPrint(&digits, "{x:0>16}", .{settings.source_id}) catch unreachable);
    }
    try out.endObject();
    try writer.writeByte('\n');
}

/// Read the sidecar of `asset` (project-relative). A missing sidecar is the
/// defaults; a broken one is the defaults plus one logged line, because a
/// typo in a settings file must never stop the asset from loading.
pub fn read(allocator: Allocator, project: *const project_mod.Project, asset: []const u8) Settings {
    const path = sidecarPath(allocator, asset) catch return default;
    defer allocator.free(path);
    const bytes = project.readFile(allocator, path, max_bytes) catch return default;
    defer allocator.free(bytes);
    var diag = Diag{};
    return parse(allocator, bytes, &diag) catch {
        log.warn("{s}: {s}; using the default import settings", .{ path, diag.message() });
        return default;
    };
}

/// Read the sidecar beside an asset named by an ABSOLUTE path — for the
/// consumers that hold a project root rather than a `Project` (the physics
/// world's mesh cache, the audio engine). Same rule as `read`: missing is the
/// defaults, broken is the defaults plus one logged line.
pub fn readAbsolute(allocator: Allocator, absolute_asset: []const u8) Settings {
    const path = sidecarPath(allocator, absolute_asset) catch return default;
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, allocator, .limited(max_bytes)) catch return default;
    defer allocator.free(bytes);
    var diag = Diag{};
    return parse(allocator, bytes, &diag) catch {
        log.warn("{s}: {s}; using the default import settings", .{ path, diag.message() });
        return default;
    };
}

/// Write (or remove) the sidecar of `asset`. Settings equal to the defaults
/// write no file: a project stays free of sidecars that say nothing. Settings
/// that break `Settings.validate` are refused with `error.InvalidField` and
/// the file on disk is left as it was — a sidecar that every loader would
/// refuse is worse than none.
pub fn write(allocator: Allocator, project: *const project_mod.Project, asset: []const u8, settings: Settings) !void {
    var diag = Diag{};
    settings.validate(&diag) catch |err| {
        log.warn("{s}: import settings not written: {s}", .{ asset, diag.message() });
        return err;
    };
    const path = try sidecarPath(allocator, asset);
    defer allocator.free(path);
    // A sidecar that does not load was read as the defaults (`read`): replacing
    // it would lose the settings in it.
    if (project.readFile(allocator, path, max_bytes)) |held| {
        defer allocator.free(held);
        _ = parse(allocator, held, &diag) catch |err| {
            log.warn("{s}: not written: the file does not load ({s}); fix or delete it first", .{ path, diag.message() });
            return err;
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const json = try encode(allocator, settings);
    if (json) |bytes| {
        defer allocator.free(bytes);
        try project.writeFile(path, bytes);
        return;
    }
    const absolute = try project.resolve(allocator, path);
    defer allocator.free(absolute);
    std.Io.Dir.cwd().deleteFile(blocking_io.io(), absolute) catch {};
}

// ─── Sprite-sheet detection ──────────────────────────────────────────────────

/// Work out the grid a sheet is cut into from its **transparent gutters**: a
/// column (or row) of pixels that is entirely alpha 0 separates cells.
///
/// The rule is deliberately strict — a wrong grid is worse than none, because
/// every frame then draws a slice of two cells:
///
/// - at least two cells on one axis, at most `max_sheet_cells` on either;
/// - every cell the same size on each axis (the runs of non-empty pixels are
///   all equal), which is what "a grid" means;
/// - the image must actually have transparency, or every image is "1 x 1".
///
/// Returns null when the picture does not meet all of that.
pub fn detectGrid(image: *const png.Image) ?SpriteSheet.Grid {
    if (image.width == 0 or image.height == 0) return null;
    const columns = countRuns(image, .column) orelse return null;
    const rows = countRuns(image, .row) orelse return null;
    if (columns == 1 and rows == 1) return null;
    return .{ .columns = columns, .rows = rows };
}

const Axis = enum { column, row };

/// How many equal runs of non-transparent pixels there are along `axis`, or
/// null when the runs are not all the same length (so it is not a grid).
fn countRuns(image: *const png.Image, axis: Axis) ?u32 {
    const count: u32 = switch (axis) {
        .column => image.width,
        .row => image.height,
    };
    var runs: u32 = 0;
    var run_length: u32 = 0;
    var first_run: u32 = 0;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        if (!sliceIsEmpty(image, axis, index)) {
            run_length += 1;
            continue;
        }
        if (run_length == 0) continue;
        if (runs == 0) first_run = run_length else if (run_length != first_run) return null;
        runs += 1;
        run_length = 0;
    }
    if (run_length > 0) {
        if (runs == 0) first_run = run_length else if (run_length != first_run) return null;
        runs += 1;
    }
    if (runs == 0 or runs > max_sheet_cells) return null;
    return runs;
}

/// Whether every pixel of one column or row is fully transparent.
fn sliceIsEmpty(image: *const png.Image, axis: Axis, index: u32) bool {
    switch (axis) {
        .column => {
            var row: u32 = 0;
            while (row < image.height) : (row += 1) {
                if (image.rgba[(@as(usize, row) * image.width + index) * 4 + 3] != 0) return false;
            }
        },
        .row => {
            var column: u32 = 0;
            while (column < image.width) : (column += 1) {
                if (image.rgba[(@as(usize, index) * image.width + column) * 4 + 3] != 0) return false;
            }
        },
    }
    return true;
}

// ─── JSON Schema ─────────────────────────────────────────────────────────────

/// File name the schema is exported under (`.zigame/schema/`).
pub const schema_file_name = "import-settings.schema.json";

/// The name `zigame schema <dir> <name>` answers to for this format. Not a
/// component, so it is not in the registry — but it IS a file people write by
/// hand, so it has to be askable for.
pub const schema_name = "ImportSettings";

/// The JSON Schema (draft 2020-12) of a sidecar, exported next to the component
/// schemas so an editor and an agent read one description of the format.
pub const schema_json =
    \\{
    \\  "$schema": "https://json-schema.org/draft/2020-12/schema",
    \\  "$id": "zigame://schema/import-settings",
    \\  "title": "Import settings",
    \\  "description": "assets/<file>.import.json - how one asset file is read. Every key is optional; a key that is absent takes the engine default.",
    \\  "type": "object",
    \\  "additionalProperties": false,
    \\  "properties": {
    \\    "color_space": {"enum": ["auto", "srgb", "linear"], "default": "auto", "description": "auto lets the slot decide (base colour and emissive sRGB, metallic-roughness and normals linear)."},
    \\    "filter": {"enum": ["linear", "nearest"], "default": "linear", "description": "Sampling for every material use of this texture; Sprite.filter and Tilemap.filter override it unless they say auto."},
    \\    "mipmaps": {"type": "boolean", "default": true, "description": "Build the mip chain on load. Off for pixel art and sprite sheets."},
    \\    "compress": {"type": "boolean", "default": true, "description": "Keep the pictures a material wears compressed on the graphics card, a quarter of the memory; one that would look worse stays as it is. Off keeps every texel of this file's."},
    \\    "sprite_sheet": {
    \\      "default": "none",
    \\      "description": "How the image is cut into cells: an explicit grid, or auto to detect it from transparent gutters.",
    \\      "oneOf": [
    \\        {"enum": ["auto", "none"]},
    \\        {"type": "object", "additionalProperties": false, "required": ["columns", "rows"],
    \\         "properties": {"columns": {"type": "integer", "minimum": 1, "maximum": 256}, "rows": {"type": "integer", "minimum": 1, "maximum": 256}}}
    \\      ]
    \\    },
    \\    "scale": {"type": "number", "exclusiveMinimum": 0, "default": 1, "description": "Uniform scale applied to a model when it loads (0.001 turns millimetres into metres)."},
    \\    "up_axis": {"enum": ["y", "z"], "default": "y", "description": "The axis the model file calls up; z rotates it -90 degrees about X on load."},
    \\    "merge": {"type": "boolean", "default": false, "description": "Concatenate every primitive of the model into one mesh (one draw call)."},
    \\    "detail_levels": {"type": "boolean", "default": true, "description": "Draw the model with fewer triangles as the camera moves away, by what a pixel can show; the levels are made when it loads. Off draws every triangle at any distance."},
    \\    "loop_start": {"type": "number", "minimum": 0, "default": 0, "description": "Seconds into the clip a loop restarts from."},
    \\    "loop_end": {"type": "number", "minimum": 0, "default": 0, "description": "Seconds into the clip a loop jumps back at; 0 is the end of the file."},
    \\    "normalize": {"type": "boolean", "default": false, "description": "Bring the clip's peak to full scale when it loads."},
    \\    "source": {"type": "string", "maxLength": 128, "description": "The name of the file an import converted this one from (crate.fbx). Written by the import."},
    \\    "source_id": {"type": "string", "pattern": "^[0-9a-f]{16}$", "description": "Stands for the original's whole path, so importing it again replaces this file. Written by the import."}
    \\  }
    \\}
    \\
;

test {
    _ = @import("import_settings_tests.zig");
}
