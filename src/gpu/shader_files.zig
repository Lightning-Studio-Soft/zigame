//! **The engine's shaders from disk** (docs/RENDERING.md → "Shaders from disk"),
//! for whoever works on them: an edit shows at the next start of zigame, without
//! building it again.
//!
//! Only a zigame built with `-Dshader-files` has this, and it asks for
//! `ZIGAME_SHADERS=<folder>`. Any other build, and so every game packaged with
//! one, has the shaders it was built with and nothing of this file.
//!
//! A pass joins its shader from whole files when the engine is compiled. So the
//! text of a file that was edited since stands in it from its first letter to
//! its last, and is replaced there (`replaced`): `pipeline_share.shaderModule`,
//! which every module goes through, is the one place that asks.
const std = @import("std");
const builtin = @import("builtin");
const shader_build = @import("shader_build");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.shaders);

pub const folder_variable = "ZIGAME_SHADERS";

/// Whether this build can read its shaders from disk.
pub const on = shader_build.names.len > 0 and builtin.link_libc and !builtin.cpu.arch.isWasm();

const largest = 1 << 20;
const allocator = std.heap.page_allocator;

/// A shader file: what it said when zigame was built, and what it says now.
pub const File = struct { name: []const u8, built: []const u8, now: []const u8 };

const built_in: [if (on) shader_build.names.len else 0]File = blk: {
    var files: [if (on) shader_build.names.len else 0]File = undefined;
    for (&files, 0..) |*file, index| {
        const name = shader_build.names[index];
        const text = @embedFile("../shaders/" ++ name);
        file.* = .{ .name = name, .built = text, .now = text };
    }
    break :blk files;
};

/// `source` with every file as it is on disk, or null when none in it was
/// edited. The caller frees it with `free`.
pub fn current(source: []const u8) ?[]u8 {
    if (comptime !on) return null;
    return replaced(allocator, source, edited()) catch null;
}

pub fn free(text: []u8) void {
    allocator.free(text);
}

var held: std.atomic.Value(bool) = .init(false);
var edits: ?[]const File = null;

/// The files that were edited. Read once: all of a run's modules are of one state.
fn edited() []const File {
    while (held.swap(true, .acquire)) std.Thread.yield() catch {};
    defer held.store(false, .release);
    if (edits) |files| return files;
    edits = &.{};
    const folder = std.mem.span(std.c.getenv(folder_variable) orelse return &.{});
    const files = differing(allocator, folder, &built_in) catch |err| {
        log.err("{s}: no shaders in {s} ({t}): the ones zigame was built with are used", .{ folder_variable, folder, err });
        return &.{};
    };
    for (files) |file| log.info("{s} as it is in {s}", .{ file.name, folder });
    if (files.len == 0) log.info("every shader in {s} is the one zigame was built with", .{folder});
    edits = files;
    return files;
}

/// Those of `files` that `folder` has another text for. A folder may hold only
/// some of them, but one with none is the wrong folder.
fn differing(arena: std.mem.Allocator, folder: []const u8, files: []const File) ![]const File {
    const io = blocking_io.io();
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{});
    defer dir.close(io);
    var found: std.ArrayList(File) = .empty;
    errdefer {
        for (found.items) |file| arena.free(file.now);
        found.deinit(arena);
    }
    var there: usize = 0;
    for (files) |file| {
        const text = dir.readFileAlloc(io, file.name, arena, .limited(largest)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        there += 1;
        if (std.mem.eql(u8, text, file.built)) {
            arena.free(text);
            continue;
        }
        errdefer arena.free(text);
        try found.append(arena, .{ .name = file.name, .built = file.built, .now = text });
    }
    if (there == 0) return error.NoShaders;
    return found.toOwnedSlice(arena);
}

/// `source` with each file's built text replaced by what it says now, wherever
/// it stands; null when none does.
fn replaced(gpa: std.mem.Allocator, source: []const u8, files: []const File) error{OutOfMemory}!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var at: usize = 0;
    while (true) {
        var next: usize = source.len;
        var hit: ?File = null;
        for (files) |file| {
            if (file.built.len == 0) continue;
            const start = std.mem.indexOfPos(u8, source, at, file.built) orelse continue;
            if (start >= next) continue;
            next = start;
            hit = file;
        }
        const file = hit orelse break;
        try out.appendSlice(gpa, source[at..next]);
        try out.appendSlice(gpa, file.now);
        at = next + file.built.len;
    }
    if (at == 0) return null;
    try out.appendSlice(gpa, source[at..]);
    return try out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "an edited shader file is replaced in every shader it was joined into, and nothing else changes" {
    const files = [_]File{
        .{ .name = "b.wgsl", .built = "fn b() {}\n", .now = "fn b() { return; }\n" },
        .{ .name = "a.wgsl", .built = "fn a() {}\n", .now = "" },
        .{ .name = "empty.wgsl", .built = "", .now = "fn never() {}\n" },
    };
    const both = (try replaced(testing.allocator, "fn a() {}\n// between\nfn b() {}\nfn b() {}\nfn main() {}\n", &files)).?;
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("// between\nfn b() { return; }\nfn b() { return; }\nfn main() {}\n", both);
    try testing.expectEqual(null, try replaced(testing.allocator, "fn main() {}\n", &files));
    try testing.expectEqual(null, try replaced(testing.allocator, "fn a() {}\n", &.{}));
}

test "only the files a folder has another text for are edits, and a folder without shaders is told" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder = buffer[0..try tmp.dir.realPathFile(io, ".", &buffer)];
    const files = [_]File{
        .{ .name = "same.wgsl", .built = "same", .now = "same" },
        .{ .name = "edited.wgsl", .built = "before", .now = "before" },
        .{ .name = "absent.wgsl", .built = "absent", .now = "absent" },
    };
    try testing.expectError(error.NoShaders, differing(testing.allocator, folder, &files));
    try tmp.dir.writeFile(io, .{ .sub_path = "same.wgsl", .data = "same" });
    try tmp.dir.writeFile(io, .{ .sub_path = "edited.wgsl", .data = "after" });
    const found = try differing(testing.allocator, folder, &files);
    defer testing.allocator.free(found);
    defer for (found) |file| testing.allocator.free(file.now);
    try testing.expectEqual(1, found.len);
    try testing.expectEqualStrings("edited.wgsl", found[0].name);
    try testing.expectEqualStrings("before", found[0].built);
    try testing.expectEqualStrings("after", found[0].now);
}

test "no shader file's text stands inside another's, or an edit of one would be made in both" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, "src/shaders", .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList(File) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wgsl")) continue;
        const text = try dir.readFileAlloc(io, entry.name, arena, .limited(largest));
        try files.append(arena, .{ .name = try arena.dupe(u8, entry.name), .built = text, .now = text });
    }
    try testing.expect(files.items.len > 100);
    if (on) try testing.expectEqual(files.items.len, built_in.len);
    for (files.items) |inner| for (files.items) |outer| {
        if (std.mem.eql(u8, inner.name, outer.name)) continue;
        if (std.mem.indexOf(u8, outer.built, inner.built) == null) continue;
        std.debug.print("{s} stands whole inside {s}\n", .{ inner.name, outer.name });
        return error.ShaderInsideAnother;
    };
}
