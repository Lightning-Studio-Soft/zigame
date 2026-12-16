//! **An FBX, an OBJ or a packed glTF on its way through `import_asset`**
//! (docs/ASSETS.md → "FBX and OBJ", "Compressed models"): turned into the
//! `.glb` the rest of the import goes on with.
//! A kit's models go through `assets/import_kit_models.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gltf = @import("../assets/gltf.zig");
const model_convert = @import("../assets/model_convert.zig");
const packed_models = @import("../assets/compressed/at_import.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// The reader this session has: its own, or the one the program installed.
pub fn converterOf(session: *const Session) ?model_convert.Converter {
    return session.asset_host.converter orelse model_convert.current();
}

/// Whether `import_asset` of `path` is a conversion.
pub fn converts(session: *const Session, path: []const u8) bool {
    return converterOf(session) != null and model_convert.formatOf(path) != null;
}

/// `bytes`, the file at `source_path`, as a `.glb`. Everything is in `arena`.
/// Its pictures and its `.mtl` are read from its own folder and nowhere else.
pub fn convert(session: *const Session, arena: std.mem.Allocator, source_path: []const u8, bytes: []const u8) api.Error!model_convert.Result {
    var folder = model_convert.DiskFiles{ .dir = std.fs.path.dirname(source_path) orelse "." };
    const request = model_convert.Request{
        .name = std.fs.path.basename(source_path),
        .format = model_convert.formatOf(source_path).?,
        .bytes = bytes,
        .files = folder.files(),
    };
    var diag = gltf.Diag{};
    return converterOf(session).?(arena, &request, &diag) catch |err| refuse(source_path, &diag, err);
}

/// The glTF in `bytes` as a plain `.glb`, or null when the engine reads it as
/// it is (docs/ASSETS.md → "Compressed models"). Everything is in `arena`.
pub fn unpack(arena: std.mem.Allocator, source_path: []const u8, bytes: []const u8) api.Error!?model_convert.Result {
    var folder = model_convert.DiskFiles{ .dir = std.fs.path.dirname(source_path) orelse "." };
    var diag = gltf.Diag{};
    return packed_models.plain(arena, bytes, folder.files(), &diag) catch |err| refuse(source_path, &diag, err);
}

fn refuse(source_path: []const u8, diag: *const gltf.Diag, err: model_convert.Error) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err("import_asset: {s} can't be read: {s}", .{ source_path, diag.message() });
    return error.InvalidField;
}
