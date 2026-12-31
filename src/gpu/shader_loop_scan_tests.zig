//! No loop of the effects' shaders runs to a number out of a buffer as it
//! stands. A shader that does not end stops the whole machine's picture until
//! the driver resets the card, so each loop has a most of its own, whatever a
//! damaged file or a frame the card refused left in the buffer:
//! `min(u32(veils.count.x), MOST_VEILS)` (docs/RENDERING.md → "A loop in a
//! shader has a most of its own").
const std = @import("std");

const allocator = std.testing.allocator;
const shader_dir = "src/shaders";

/// The first line of `source` with a loop that nothing in the shader ends,
/// counted from 1, or null.
fn endless(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        const before = source[0 .. @intFromPtr(raw.ptr) - @intFromPtr(source.ptr)];
        if (std.mem.startsWith(u8, line, "loop")) return number;
        const condition = if (std.mem.startsWith(u8, line, "for ("))
            part(line["for (".len..], ';', 1) orelse return number
        else if (std.mem.startsWith(u8, line, "while ("))
            line["while (".len..]
        else
            continue;
        const below = std.mem.lastIndexOfScalar(u8, condition, '<') orelse return number;
        if (!hasAMost(condition[below + 1 ..], before, 0)) return number;
    }
    return null;
}

/// Whether `value` can't be more than a number the shader itself names.
/// `before` is the source up to the line it stands in.
fn hasAMost(value: []const u8, before: []const u8, deep: usize) bool {
    const text = std.mem.trim(u8, value, " =");
    if (text.len == 0 or deep > 8) return false;
    if (std.ascii.isDigit(text[0]) and std.mem.indexOfAny(u8, text, " (") == null) return true;
    if (inside(text, "arrayLength(") != null) return true;
    if (inside(text, "min(")) |of| return hasAMost(part(of, ',', 0) orelse "", before, deep + 1) or hasAMost(part(of, ',', 1) orelse "", before, deep + 1);
    if (inside(text, "clamp(")) |of| return hasAMost(part(of, ',', 2) orelse "", before, deep + 1);
    if (inside(text, "select(")) |of| return hasAMost(part(of, ',', 0) orelse "", before, deep + 1) and hasAMost(part(of, ',', 1) orelse "", before, deep + 1);
    if (std.mem.indexOf(u8, text, " * ")) |at| return hasAMost(text[0..at], before, deep + 1) and hasAMost(text[at + 3 ..], before, deep + 1);
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    // A constant, and a core's number among the at most 256 of its group.
    if (std.ascii.isUpper(text[0])) return true;
    const function = before[std.mem.lastIndexOf(u8, before, "\nfn ") orelse 0 ..];
    var buffer: [96]u8 = undefined;
    if (std.mem.indexOf(u8, function, std.fmt.bufPrint(&buffer, "local_invocation_index) {s}:", .{text}) catch return false) != null) return true;
    const named = std.fmt.bufPrint(&buffer, "let {s} = ", .{text}) catch return false;
    const at = std.mem.lastIndexOf(u8, function, named) orelse return false;
    const rest = function[at + named.len ..];
    return hasAMost(rest[0 .. std.mem.indexOfScalar(u8, rest, ';') orelse return false], before, deep + 1);
}

/// What stands in the brackets of `text`, when the whole of it is `call`.
fn inside(text: []const u8, call: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, call)) return null;
    const rest = text[call.len..];
    const first = part(rest, ')', 0) orelse return null;
    return if (first.len + 1 == rest.len) first else null;
}

/// Number `which` of the parts of `text` between `mark`s that stand in no
/// brackets of their own, or null.
fn part(text: []const u8, mark: u8, which: usize) ?[]const u8 {
    var open: usize = 0;
    var begins: usize = 0;
    var number: usize = 0;
    for (text, 0..) |byte, at| {
        if (open == 0 and byte == mark) {
            if (number == which) return text[begins..at];
            number += 1;
            begins = at + 1;
        }
        if (byte == '(') open += 1;
        if (byte == ')') {
            if (open == 0) break;
            open -= 1;
        }
    }
    return if (number == which and mark == ',') text[begins..] else null;
}

test "every loop of the effects' shaders has a most of its own" {
    const io = std.testing.io;
    var directory = try std.Io.Dir.cwd().openDir(io, shader_dir, .{ .iterate = true });
    defer directory.close(io);
    var read: usize = 0;
    var bad: usize = 0;
    var files = directory.iterate();
    while (try files.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "effects_") or !std.mem.endsWith(u8, entry.name, ".wgsl")) continue;
        const source = try directory.readFileAlloc(io, entry.name, allocator, .limited(1 << 20));
        defer allocator.free(source);
        read += 1;
        if (endless(source)) |line| {
            bad += 1;
            std.debug.print("{s}/{s}:{d}: a loop runs to a number nothing in the shader bounds\n", .{ shader_dir, entry.name, line });
        }
    }
    try std.testing.expect(read > 15);
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "the scan knows a loop that a buffer can keep going, and what is fine" {
    for ([_][]const u8{
        "for (var i = 0u; i < cluster.count; i = i + 1u) {",
        "for (var i = 0u; i < u32(fluid.moved.w); i = i + 1u) {",
        "for (var deep = 0.0; deep < hottest.cells.z; deep = deep + long) {",
        "let steps = clamp(ceil(cells * 0.8), 2.0, box.cells.w);\nfor (var i = 0.0; i < steps; i = i + 1.0) {",
        "let count = u32(veils.count.x);\nfor (var i = 0u; i < count; i = i + 1u) {",
        "let sums = (DIGITS * round.tiles + TILE - 1u) / TILE;\nfor (var i = 0u; i < sums; i = i + 1u) {",
        "for (var i = 0u; i < min(a.x, b.y); i = i + 1u) {",
        "for (var i = 0u; i < 2u * count; i = i + 1u) {",
        "for (var i = 0u; ; i = i + 1u) {",
        "while (link != 0u) {",
        "loop {",
    }) |source| try std.testing.expect(endless(source) != null);
    for ([_][]const u8{
        "for (var i = 0u; i < 4u; i = i + 1u) {",
        "for (var i = 1u; i <= MOST; i = i << 1u) {",
        "for (var i = 0u; i < min(cluster.count, arrayLength(&lights)); i = i + 1u) {",
        "let count = clamp(shadow_data.count, 1u, 4u);\nfor (; i < count; i = i + 1u) {",
        "let looks = select(select(1u, 5u, large > 4.0), 16u, large > 24.0);\nfor (var i = 0u; i < looks; i = i + 1u) {",
        "let sums = min((DIGITS * round.tiles + TILE - 1u) / TILE, arrayLength(&all));\nfor (var i = 0u; i < sums; i = i + 1u) {",
        "let deep = select(2u, 1u, flat);\nfor (var i = 0u; i < 4u * deep; i = i + 1u) {",
        "fn cs(@builtin(local_invocation_index) local: u32) {\nfor (var i = 0u; i < local; i = i + 1u) {",
        "// for (var i = 0u; i < cluster.count; i = i + 1u) {",
    }) |source| try std.testing.expectEqual(@as(?usize, null), endless(source));
}
