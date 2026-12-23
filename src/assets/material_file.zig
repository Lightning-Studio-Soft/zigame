//! `assets/materials/<name>.json` — a `Material` in a file, so a surface can be
//! authored once and worn by any number of entities (docs/ASSETS.md →
//! "Materials as files").
//!
//! The file **is** the component: the same keys, the same JSON conventions, the
//! same JSON Schema (`zigame schema <dir> Material`), the same validation.
//! There is no second format and no second parser — this module hands the bytes
//! to `scene/serialization.zig`'s field walker with the `Material` metadata, so
//! a field added to the component is in material files the same day, spelled
//! the same way, with the same range checks.
//!
//! ```json
//! {
//!   "base_color": [0.55, 0.35, 0.2, 1],
//!   "roughness": 0.8,
//!   "base_color_texture": "assets/textures/oak.png"
//! }
//! ```
//!
//! An entity wears one by naming it where a colour would go:
//! `MeshRenderer.material = "assets/materials/wood.json"`. An inline `Material`
//! component on the same entity **wins** — it is the more specific authoring,
//! and it is what a one-off tweak in the inspector writes.
//!
//! Core layer: no GPU. `assets/cache.zig` caches the parsed value and drops it
//! when the file changes on disk, exactly like a texture.
const std = @import("std");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const asset_path = @import("asset_path.zig");
const formats = @import("../project/formats.zig");

pub const Material = components.MaterialComponent;

/// Directory the engine's own presets ship in and the editor's palette reads.
/// Nothing enforces it — any `.json` under `assets/` works — but a project that
/// keeps its materials together is one an `/assets` sheet can group.
pub const directory = "assets/materials";

/// Largest material file the engine reads.
pub const max_bytes: usize = 64 * 1024;

pub const ParseError = error{
    /// Not JSON, or not a JSON object.
    InvalidJson,
    /// A key or value does not match the `Material` component; `Diag` says which.
    InvalidField,
    OutOfMemory,
};

/// What went wrong, in the same words the scene loader uses for the same
/// mistake in a scene file.
pub const Diag = struct {
    inner: serialization.Diag = .{},
    buffer: [160]u8 = undefined,
    length: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        if (self.length > 0) return self.buffer[0..self.length];
        return self.inner.message();
    }

    fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }
};

/// True when `path` names a material file rather than a texture or a preset:
/// a `.json` under `assets/`. A material slot is the only place a `.json` can
/// appear, so the extension is enough.
pub fn isMaterialFile(path: []const u8) bool {
    return asset_path.kindOf(path) == .material;
}

/// Parse a material file into the component it describes.
pub fn parse(allocator: std.mem.Allocator, json: []const u8, diag: *Diag) ParseError!Material {
    // A `Diag` reused across several parses must not answer with the previous
    // one's message; `zigame check` walks a whole project through one.
    diag.length = 0;
    diag.inner = .{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        diag.set("expected a JSON object of Material fields", .{});
        return error.InvalidJson;
    }

    const document = formats.today(parsed.arena.allocator(), .material, parsed.value) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .material, parsed.value, err)});
        return error.InvalidJson;
    };

    var material = Material{};
    const meta = &components.material_meta;
    serialization.applyComponentJsonDiag(meta, @ptrCast(&material), document, &diag.inner) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidField,
    };
    return material;
}

/// Encode a material as the file it would be written from — every field, in the
/// registry's order, so a preset the engine ships and one a person saves look
/// the same. Caller frees.
pub fn encode(allocator: std.mem.Allocator, material: Material) error{OutOfMemory}![]u8 {
    var copy = material;
    return formats.stamp(allocator, .material, try serialization.componentToJson(allocator, &components.material_meta, @ptrCast(&copy)));
}

test {
    _ = @import("material_file_tests.zig");
}
