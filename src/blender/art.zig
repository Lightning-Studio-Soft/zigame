//! **`art/`, the project's Blender sources** (docs/ASSETS.md →
//! "The art pipeline" → "`art/` sources"): where `.blend` files live, and
//! which `assets/` file each one exports to.
//!
//! The mapping is plain files, like everything else in a project:
//!
//! - **By convention**, `art/<name>.blend` exports to `assets/models/<name>.glb`.
//! - **By sidecar**, `art/<name>.blend.export.json` names where instead —
//!   `{"to": "assets/enemies/wisp.glb", "object": "Wisp"}` — and what to export.
//! - **Render-only**, a sidecar holding `{"export": false}`: the `.blend` is
//!   only rendered (a backdrop, a menu scene) and exports nothing on save.
//!
//! A `.blend` saved under `art/` is exported to its twin by the watcher
//! (`ops/art_ops.zig`), so the preview hot-reloads the asset as it does for
//! any file under `assets/`. Nothing here runs Blender; it only answers paths.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const formats = @import("../project/formats.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The folder, without a slash.
pub const folder = "art";
/// The prefix a project-relative source path has.
pub const prefix = folder ++ "/";
/// The sidecar's suffix (`hero.blend.export.json`).
pub const sidecar_suffix = ".export.json";
/// Where a source with no sidecar exports to.
pub const default_target_folder = "assets/models/";
/// Largest sidecar read.
pub const max_sidecar_bytes: usize = 64 * 1024;

/// Whether `path` (project-relative, forward slashes) is a `.blend` under `art/`.
pub fn isSource(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return std.ascii.endsWithIgnoreCase(path, ".blend");
}

/// Whether `path` is a source's sidecar.
pub fn isSidecar(path: []const u8) bool {
    return std.mem.startsWith(u8, path, prefix) and std.mem.endsWith(u8, path, sidecar_suffix);
}

/// `art/hero.blend` → `hero`.
pub fn stem(source: []const u8) []const u8 {
    const base = std.fs.path.basename(source);
    return base[0 .. base.len - ".blend".len];
}

/// What a sidecar says. Strings borrow the arena.
pub const Mapping = struct {
    /// Project-relative `.glb` under `assets/`.
    to: []const u8,
    /// Only this object ("" is everything visible).
    object: []const u8 = "",
    /// False when the sidecar says `"export": false`: a render-only `.blend`
    /// the watcher leaves alone (`to` is still the convention's).
    exports: bool = true,
    /// A sidecar named it (else the convention did).
    from_sidecar: bool = false,
};

/// Why a sidecar or a target is refused.
pub const Error = error{
    /// The target is not `assets/….glb` inside the project.
    BadTarget,
    /// The sidecar is not the JSON it should be.
    BadSidecar,
    OutOfMemory,
};

/// The target a caller named (`blender_export`'s `to`), checked: under
/// `assets/`, a `.glb`, no climbing out. Answers it normalised.
pub fn checkTarget(arena: Allocator, to: []const u8) Error![]const u8 {
    if (to.len == 0 or asset_path.escapesProject(to)) return error.BadTarget;
    const normalized = try arena.dupe(u8, to);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    if (!std.mem.startsWith(u8, normalized, "assets/")) return error.BadTarget;
    if (!std.ascii.endsWithIgnoreCase(normalized, ".glb")) return error.BadTarget;
    if (std.mem.indexOf(u8, normalized, "//") != null) return error.BadTarget;
    return normalized;
}

/// The `assets/` twin of `source`: the sidecar's `to` when `art/<name>.blend
/// .export.json` exists beside it in `project_root`, else the convention.
pub fn mappingFor(arena: Allocator, io: std.Io, project_root: []const u8, source: []const u8) Error!Mapping {
    const sidecar_relative = try std.fmt.allocPrint(arena, "{s}{s}", .{ source, sidecar_suffix });
    const sidecar_path = try std.fs.path.join(arena, &.{ project_root, sidecar_relative });
    if (Dir.cwd().readFileAlloc(io, sidecar_path, arena, .limited(max_sidecar_bytes))) |bytes| {
        return readSidecar(arena, bytes, source);
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return .{ .to = try defaultTarget(arena, source) };
}

/// `assets/models/<name>.glb`.
pub fn defaultTarget(arena: Allocator, source: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}.glb", .{ default_target_folder, stem(source) });
}

/// Read a sidecar's bytes. A sidecar without `to` keeps the convention.
pub fn readSidecar(arena: Allocator, bytes: []const u8, source: []const u8) Error!Mapping {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadSidecar,
    };
    defer parsed.deinit();
    const document = formats.today(parsed.arena.allocator(), .art_export, parsed.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NewerFile, error.NoNumber => error.BadSidecar,
    };
    const object = switch (document) {
        .object => |object| object,
        else => return error.BadSidecar,
    };
    var mapping: Mapping = .{ .to = try defaultTarget(arena, source), .from_sidecar = true };
    if (object.get("to")) |value| {
        if (value != .string) return error.BadSidecar;
        mapping.to = try checkTarget(arena, value.string);
    }
    if (object.get("export")) |value| {
        if (value != .bool) return error.BadSidecar;
        mapping.exports = value.bool;
    }
    if (object.get("object")) |value| {
        if (value != .string) return error.BadSidecar;
        mapping.object = try arena.dupe(u8, value.string);
    }
    return mapping;
}

/// Every `.blend` under `art/` in `project_root`, project-relative with
/// forward slashes, sorted. Empty when there is no `art/`.
pub fn listSources(arena: Allocator, io: std.Io, project_root: []const u8) error{OutOfMemory}![]const []const u8 {
    const art_dir = try std.fs.path.join(arena, &.{ project_root, folder });
    var dir = Dir.cwd().openDir(io, art_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, io);
    var list: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".blend")) continue;
        const relative = try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, entry.path });
        std.mem.replaceScalar(u8, relative, '\\', '/');
        try list.append(arena, relative);
    }
    const sources = try list.toOwnedSlice(arena);
    std.mem.sort([]const u8, sources, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    return sources;
}

test {
    _ = @import("art_tests.zig");
}
