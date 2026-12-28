//! How a `MeshRenderer` names an asset file: a project-relative path under
//! `assets/` (the prefix may be omitted, back slashes are accepted), optionally
//! followed by `#Name` to pick one node of a glTF file. Pure string work shared
//! by the renderer's asset cache and `zigame check`.
const std = @import("std");
const picture = @import("../image/picture.zig");

/// What an asset path refers to, by extension (case-insensitive).
pub const Kind = enum {
    /// `.gltf` or `.glb`: a mesh file (`gltf.zig`).
    gltf,
    /// `.png`, `.jpg` or `.jpeg`: a texture (`image/picture.zig`).
    picture,
    /// `.json`: a material file (`assets/material_file.zig`). A `.json` can
    /// only ever be a material where an asset reference is expected — a scene
    /// is named in `project.json`, never from a component.
    material,
    /// `.wgsl`: a material or screen shader (`Material.shader` or `PostProcess.shader`,
    /// docs/RENDERING.md → "Custom materials").
    shader,
    /// `.cube`: a colour grading LUT (`PostProcess.lut`, `assets/cube_lut.zig`).
    lut,
    unknown,
};

/// Directory every asset reference is resolved under.
pub const assets_dir = "assets";

/// Longest normalised asset path (`normalize` fails beyond it).
pub const max_path_len = 256;

/// A parsed reference: the file (as written, before `normalize`) and the
/// optional `#Name` selector.
pub const Ref = struct {
    path: []const u8,
    /// The node (or mesh) name after `#`, or null for "the whole file".
    fragment: ?[]const u8 = null,
};

/// Split `text` at its first `#`: `assets/x.glb#Crate` → path + fragment.
pub fn parseRef(text: []const u8) Ref {
    const hash = std.mem.indexOfScalar(u8, text, '#') orelse return .{ .path = text };
    const fragment = text[hash + 1 ..];
    return .{ .path = text[0..hash], .fragment = if (fragment.len == 0) null else fragment };
}

/// The kind of file `path` names, by its extension.
pub fn kindOf(path: []const u8) Kind {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".glb") or std.ascii.eqlIgnoreCase(ext, ".gltf")) return .gltf;
    if (picture.isPicturePath(path)) return .picture;
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return .material;
    if (std.ascii.eqlIgnoreCase(ext, ".wgsl")) return .shader;
    if (std.ascii.eqlIgnoreCase(ext, ".cube")) return .lut;
    return .unknown;
}

/// True when `text` looks like an asset file reference rather than a primitive
/// or material name: it starts with `assets/` or has a known extension.
pub fn isAssetRef(text: []const u8) bool {
    const ref = parseRef(text);
    if (std.mem.startsWith(u8, ref.path, assets_dir ++ "/") or std.mem.startsWith(u8, ref.path, assets_dir ++ "\\")) return true;
    return kindOf(ref.path) != .unknown;
}

/// The canonical project-relative form of `path`: forward slashes, the
/// `assets/` prefix added when missing. Returns null when the result does not
/// fit `buffer` or the path is empty.
pub fn normalize(buffer: []u8, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    const has_prefix = std.mem.startsWith(u8, path, assets_dir ++ "/") or std.mem.startsWith(u8, path, assets_dir ++ "\\");
    const prefix: []const u8 = if (has_prefix) "" else assets_dir ++ "/";
    if (prefix.len + path.len > buffer.len) return null;
    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[prefix.len..][0..path.len], path);
    const out = buffer[0 .. prefix.len + path.len];
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// True when `rel`, joined under a folder, could name a file outside it (an
/// asset must stay in the project): a `..` component, an absolute path (`/x`,
/// `\x`, `\\server\x`), a drive (`C:\x`, `C:x`), or a NUL byte (a C path
/// stops there, so the file opened is not the one checked).
pub fn escapesProject(rel: []const u8) bool {
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return true;
    if (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) return true;
    if (rel.len >= 2 and rel[1] == ':') return true;
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

/// `root` joined with `rel` when `rel` stays inside it (`escapesProject`), or
/// null — for every reader that holds a project ROOT rather than a `Project`
/// and a path a file wrote (a screen's `Image`, a `Tilemap.map` the physics
/// reads, a `Collider.mesh`). An empty `rel` names no file. Caller frees.
pub fn joinUnder(allocator: std.mem.Allocator, root: []const u8, rel: []const u8) error{OutOfMemory}!?[]u8 {
    if (rel.len == 0 or escapesProject(rel)) return null;
    return try std.fs.path.join(allocator, &.{ root, rel });
}

test {
    _ = @import("asset_path_tests.zig");
}
