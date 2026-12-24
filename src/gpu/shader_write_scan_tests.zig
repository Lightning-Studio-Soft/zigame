//! No shader of the engine writes one lane of a local vector by a running
//! index (`lit[i] = …`). NVIDIA's Vulkan driver lost such a write inside a
//! loop: no sun cast a shadow on an RTX 4080 SUPER, while the same shader was
//! right on AMD and Apple (2026-12-13; docs/RENDERING.md → "What a lit pixel
//! costs"). Only that card can fail the pictures, so this fails everywhere.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const shader_dir = "src/shaders";

/// The first line of `source` that writes so, counted from 1, or null.
fn runningWrite(source: []const u8) ?usize {
    var names: [64][]const u8 = undefined;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        // A function ends at the margin, and its names with it.
        if (std.mem.startsWith(u8, raw, "}")) count = 0;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "//")) continue;
        if (localVector(line)) |name| {
            if (count < names.len) {
                names[count] = name;
                count += 1;
            }
            continue;
        }
        for (names[0..count]) |name| if (writesByIndex(line, name)) return number;
    }
    return null;
}

/// The name a `var` line gives a vector, or null.
fn localVector(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "var ")) return null;
    const rest = line["var ".len..];
    const end = std.mem.indexOfAny(u8, rest, ":= ") orelse return null;
    const value = std.mem.trimStart(u8, rest[end..], ":= ");
    return if (std.mem.startsWith(u8, value, "vec")) rest[0..end] else null;
}

/// Whether `line` has `name[<anything but a number>]` left of an assignment.
fn writesByIndex(line: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, name)) |at| {
        from = at + name.len;
        if (at > 0 and (std.ascii.isAlphanumeric(line[at - 1]) or line[at - 1] == '_' or line[at - 1] == '.')) continue;
        if (from >= line.len or line[from] != '[') continue;
        const close = std.mem.indexOfScalarPos(u8, line, from, ']') orelse continue;
        const index = std.mem.trimEnd(u8, line[from + 1 .. close], "ui");
        if (index.len > 0 and std.mem.indexOfNone(u8, index, "0123456789") == null) continue;
        const after = std.mem.trimStart(u8, line[close + 1 ..], " ");
        if (after.len < 2) continue;
        if (after[0] == '=' and after[1] != '=') return true;
        if (std.mem.indexOfScalar(u8, "+-*/", after[0]) != null and after[1] == '=') return true;
    }
    return false;
}

test "no shader writes a lane of a local vector by a running index" {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, shader_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var read: usize = 0;
    var wrong: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".wgsl")) continue;
        const source = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 20));
        defer allocator.free(source);
        read += 1;
        if (runningWrite(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: writes a vector's lane by a running index; use a plain `if` (this file says why)\n", .{ shader_dir, entry.path, line });
        }
    }
    try std.testing.expect(read > 20);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "the scan knows the line that lost the shadows, and what is fine" {
    const lost =
        \\fn sun() -> f32 {
        \\    var lit = vec2<f32>(1.0, 1.0);
        \\    for (var i: u32 = 0u; i < layers; i = i + 1u) {
        \\        lit[i] = sample(i);
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, 4), runningWrite(lost));
    try std.testing.expectEqual(@as(?usize, 3), runningWrite("fn f() {\n    var sum: vec3<f32>;\n    sum[axis] += 1.0;\n}"));
    const fine =
        \\fn f() {
        \\    var lit = vec2<f32>(1.0, 1.0);
        \\    var best: f32 = 1.0;
        \\    lit[0] = 1.0;
        \\    lit[1u] = 1.0;
        \\    if (lit[i] == 1.0) { best = lit[i]; }
        \\    // lit[i] = 2.0;
        \\}
        \\fn g() {
        \\    lit[i] = 3.0;
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), runningWrite(fine));
}
