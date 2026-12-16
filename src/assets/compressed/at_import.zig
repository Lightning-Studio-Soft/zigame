//! **A packed glTF model on its way into a project** (docs/ASSETS.md →
//! "Compressed models"): what every import door asks of `convert.zig`. The
//! answer has the shape an FBX's has (`model_convert.Result`), so the rest of
//! an import goes on the same way.
const builtin = @import("builtin");
const std = @import("std");
const asset_path = @import("../asset_path.zig");
const placeError = @import("../converted_import.zig").placeError;
const glb_writer = @import("../glb_writer.zig");
const gltf = @import("../gltf.zig");
const import_mod = @import("../import.zig");
const import_settings = @import("../import_settings.zig");
const model_convert = @import("../model_convert.zig");
const project_mod = @import("../../project/project.zig");
const blocking_io = @import("../../util/blocking_io.zig");
const span = @import("../../util/span.zig");
const convert_mod = @import("convert.zig");
const Budget = @import("budget.zig").Budget;

const Allocator = std.mem.Allocator;

/// A game in a browser imports nothing, so its build has no decoder in it.
const here = !builtin.target.cpu.arch.isWasm();

/// The plain `.glb` made of the model in `bytes`, in `arena`; null when the
/// engine reads it as it is. `files` reads what a `.gltf` names beside itself,
/// and may keep its pictures as files (`model_convert.Files.shareFn`).
pub fn plain(arena: Allocator, bytes: []const u8, files: ?model_convert.Files, diag: *gltf.Diag) model_convert.Error!?model_convert.Result {
    if (!here) return null;
    const resolver: ?gltf.Resolver = if (files) |from| .{ .ctx = from.ctx, .loadFn = from.loadFn } else null;
    var budget = Budget.init(std.heap.page_allocator);
    var work = std.heap.ArenaAllocator.init(budget.allocator());
    defer work.deinit();
    const made = convert_mod.convertSharing(work.allocator(), &budget, bytes, resolver, files, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // One that can't even be opened is for the engine's reader to refuse, or take.
        else => return if ((try convert_mod.look(arena, bytes)).any()) error.InvalidModel else null,
    } orelse return null;
    return .{
        .glb = try arena.dupe(u8, made.glb),
        .metres = false,
        .warnings = &.{},
        .said = try std.fmt.allocPrint(arena, "held {f}, which the import rewrote as plain glTF", .{made.found}),
    };
}

// ─── A model that is in the project already ─────────────────────────────────

/// Where in the project `path` is (absolute, or relative to this process's
/// folder), or null when it is somewhere else. `assets/…` that names no file
/// here is looked for in the project: that is how everything else names it.
pub fn within(allocator: Allocator, project: *const project_mod.Project, path: []const u8) error{OutOfMemory}!?[]u8 {
    const root = try realPath(allocator, project.root) orelse return null;
    defer allocator.free(root);
    const real = try realPath(allocator, path) orelse named: {
        if (!std.mem.startsWith(u8, path, asset_path.assets_dir ++ "/")) return null;
        const absolute = project.resolve(allocator, path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        defer allocator.free(absolute);
        break :named try realPath(allocator, absolute) orelse return null;
    };
    defer allocator.free(real);
    if (real.len <= root.len + 1 or !std.mem.startsWith(u8, real, root) or !std.fs.path.isSep(real[root.len])) return null;
    const rel = try allocator.dupe(u8, real[root.len + 1 ..]);
    for (rel) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return rel;
}

fn realPath(allocator: Allocator, path: []const u8) error{OutOfMemory}!?[:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(blocking_io.io(), path, allocator) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Put the plain copy where the packed model is, so everything that uses it
/// goes on using it. A `.gltf` stays one, with its data in `<stem>.plain.bin`.
pub fn replace(allocator: Allocator, project: *const project_mod.Project, path: []const u8, glb: []const u8) import_mod.PlaceError!void {
    if (std.ascii.endsWithIgnoreCase(path, ".gltf")) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const bin_path = try std.fmt.allocPrint(arena.allocator(), "{s}.plain.bin", .{path[0 .. path.len - ".gltf".len]});
        const halves = try apart(arena.allocator(), glb, try glb_writer.uriOf(arena.allocator(), std.fs.path.basenamePosix(bin_path)));
        if (halves.bin.len > 0) project.writeFile(bin_path, halves.bin) catch |err| return placeError(err);
        project.writeFile(path, halves.json) catch |err| return placeError(err);
    } else {
        project.writeFile(path, glb) catch |err| return placeError(err);
    }
    var settings = import_settings.read(allocator, project, path);
    if (settings.source.length > 0) return;
    settings.source = .of(std.fs.path.basenamePosix(path));
    import_settings.write(allocator, project, path, settings) catch {};
}

const Pair = struct { json: []const u8, bin: []const u8 };

/// A `.glb` this module made, as the `.gltf` and the `.bin` beside it.
fn apart(arena: Allocator, glb: []const u8, bin_name: []const u8) error{OutOfMemory}!Pair {
    const json_length: usize = std.mem.readInt(u32, glb[12..16], .little);
    const json = glb[20..][0..json_length];
    // With no buffer there is no second part.
    const bin_at = 20 + json_length + 8;
    const bin: []const u8 = if (bin_at <= glb.len) glb[bin_at..] else "";
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // `convert` wrote it.
    };
    if (root.object.getPtr("buffers")) |buffers| {
        try buffers.array.items[0].object.put(arena, "uri", .{ .string = bin_name });
    }
    const text = std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_1 }) catch return error.OutOfMemory;
    return .{ .json = text, .bin = bin };
}

/// What a model file on disk holds that a game can't read, for `zigame check`:
/// only its JSON is read, since every texture says there what it is. A file
/// that can't be read holds nothing: the reader says why.
pub fn lookAt(allocator: Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!convert_mod.Found {
    if (!here) return .{};
    const part = (try readJson(allocator, io, path)) orelse return .{};
    defer allocator.free(part.json);
    return convert_mod.lookAt(allocator, part.json, part.has_bin);
}

const JsonPart = struct { json: []u8, has_bin: bool };

fn readJson(allocator: Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?JsonPart {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const size = file.length(io) catch return null;
    var header: [20]u8 = undefined;
    const start = file.readPositionalAll(io, &header, 0) catch return null;
    const binary = start >= 4 and std.mem.readInt(u32, header[0..4], .little) == gltf.glb_magic;
    if (binary and start < header.len) return null;
    const at: u64 = if (binary) header.len else 0;
    const length: u64 = if (binary) std.mem.readInt(u32, header[12..16], .little) else size;
    if (!span.fits(u64, at, length, size) or length > gltf.max_file_bytes) return null;
    const json = try allocator.alloc(u8, @intCast(length));
    errdefer allocator.free(json);
    const got = file.readPositionalAll(io, json, at) catch 0;
    if (got == json.len) return .{ .json = json, .has_bin = binary and at + length + 8 <= size };
    allocator.free(json);
    return null;
}

test {
    _ = @import("at_import_tests.zig");
}
