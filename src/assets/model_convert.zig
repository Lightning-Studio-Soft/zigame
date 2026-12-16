//! **Models the engine doesn't read, and the hook that turns them into one it
//! does** (docs/ASSETS.md → "FBX and OBJ"). The runtime, the browser and a
//! packaged game read glTF only; an `.fbx` or an `.obj` is written as a `.glb`
//! when it is imported, and only then.
//!
//! The reader is C (vendor/ufbx), which the core tier, the browser build and
//! `zigame-server` don't link. So this file holds no reader: `src/main.zig`
//! hands the import doors one (`install`, `assets/fbx.zig`), and where none is
//! installed these files are refused as they always were.
const std = @import("std");
const gltf = @import("gltf.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;

/// A model format that is converted on import.
pub const Format = enum {
    fbx,
    obj,

    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .fbx => ".fbx",
            .obj => ".obj",
        };
    }
};

/// The convertible format `path`'s extension names, or null.
pub fn formatOf(path: []const u8) ?Format {
    const found = std.fs.path.extension(path);
    for (std.enums.values(Format)) |format| {
        if (std.ascii.eqlIgnoreCase(found, format.extension())) return format;
    }
    return null;
}

/// Whether `path` is read only as part of another model: an `.obj` names its
/// `.mtl`, which is not a model of its own.
pub fn isCompanion(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".mtl");
}

/// Where the files a model names come from.
pub const Files = struct {
    ctx: *anyopaque,
    /// The file at `path`, relative to the model's folder and already held to
    /// `gltf.externalPath`'s rule; `error.FileNotFound` when there is none.
    loadFn: *const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8,
    /// A picture called `name` anywhere else the import reaches (a kit's
    /// `Textures/` folder beside its `Models/`); null when there is none.
    searchFn: ?*const fn (ctx: *anyopaque, allocator: Allocator, name: []const u8) anyerror!?[]u8 = null,
    /// Keep a picture as a file of its own at `path` (relative to the model's
    /// folder), so a kit's models share it. Answers the path it is at, or
    /// null: hold it in the `.glb`.
    shareFn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8, bytes: []const u8) anyerror!?[]const u8 = null,
};

pub const Request = struct {
    /// The model's file name: what its messages and its only clip are called.
    name: []const u8,
    format: Format,
    bytes: []const u8,
    /// Null for a model that came alone (a download of one file).
    files: ?Files = null,
};

/// What a conversion made. Every slice is in the allocator `convert` was given.
pub const Result = struct {
    glb: []u8,
    /// The file said what one unit is, so the `.glb` is in metres and the
    /// units ladder (`import.unitScaleFor`) has nothing to guess.
    metres: bool,
    /// One line each: what was left out, and each texture that wasn't found.
    warnings: []const []const u8,
    /// What the import says happened, after the file's name.
    said: []const u8 = "was converted to .glb, which is what the project keeps",
};

pub const Error = error{
    OutOfMemory,
    /// Not a model the reader takes; the `Diag` says why.
    InvalidModel,
};

/// Turns a model into a `.glb`. `arena` is the caller's and holds the result
/// and the working memory: hand it one that ends with the import.
pub const Converter = *const fn (arena: Allocator, request: *const Request, diag: *gltf.Diag) Error!Result;

var installed: ?Converter = null;

/// Hand the import doors a reader. Called once, before any command runs
/// (`src/main.zig`), so nothing here is locked.
pub fn install(converter: Converter) void {
    installed = converter;
}

/// The reader this program has, or null.
pub fn current() ?Converter {
    return installed;
}

/// Whether `path` is a model this program turns into a `.glb` on import.
pub fn converts(path: []const u8) bool {
    return installed != null and formatOf(path) != null;
}

/// The files beside a model on disk.
pub const DiskFiles = struct {
    /// The model's own folder: nothing outside it is read.
    dir: []const u8,

    pub fn files(self: *DiskFiles) Files {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8 {
        const self: *DiskFiles = @ptrCast(@alignCast(ctx));
        const absolute = try std.fs.path.join(allocator, &.{ self.dir, path });
        defer allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(gltf.max_file_bytes));
    }
};

test "formatOf: .fbx and .obj in any case, and nothing the engine already reads" {
    try std.testing.expectEqual(@as(?Format, .fbx), formatOf("Models/Crate.FBX"));
    try std.testing.expectEqual(@as(?Format, .obj), formatOf("crate.obj"));
    for ([_][]const u8{ "crate.glb", "crate.gltf", "crate.mtl", "crate.blend", "fbx", "crate" }) |path| {
        try std.testing.expectEqual(@as(?Format, null), formatOf(path));
    }
    try std.testing.expect(isCompanion("crate.MTL"));
}
