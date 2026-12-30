//! Lines of the engine's shaders that one kind of machine gets wrong, so that
//! they fail on every other one too.
//!
//! No shader writes one lane of a local or private vector by a running index
//! (`lit[i] = …`). NVIDIA's Vulkan driver lost such a write inside a loop: no
//! sun cast a shadow on an RTX 4080 SUPER, while the same shader was right on
//! AMD and Apple (2026-12-13; docs/RENDERING.md → "What a lit pixel costs").
//!
//! And none adds up a whole `vec3<i32>` that lies in a structure
//! (`pair.number + step`). It lies packed there, wgpu writes the sum as one of
//! `as_type<uint3>`, and Metal's compiler refuses that: the light probes had no
//! shader on any Mac (docs/RENDERING.md, by "Metal has no sum").
//!
//! And none writes into an array of a local structure by a running index
//! (`out.all[out.count] = other`). Direct3D's older compiler has no such write: it
//! unrolls the loop around it, and where it can't it refuses the shader ("array
//! reference cannot be used as an l-value").
//!
//! And none reads an atomic without its function (`found.rays` in place of
//! `atomicLoad(&found.rays)`). wgpu's compiler takes that, and a browser's refuses the
//! whole shader: WGSL has no such read.
//!
//! And none leaves to the reader which of two operators comes first where WGSL wants parentheses:
//! `&`, `|` and `^` beside any other (`place / 2u & one`), a shift beside a sum, `&&` beside `||`.
//! wgpu's compiler takes that too, and a browser's refuses the whole shader.
//!
//! And none rounds a number by packing and unpacking it at once
//! (`unpack2x16float(pack2x16float(depth))`). NVIDIA's Vulkan driver gives the
//! number back as it was, and what counts on the rounding is wrong by the rest of
//! it (docs/RENDERING.md → "What a lit pixel costs").
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;
const shader_dir = "src/shaders";

/// The first line of `source` that writes so, counted from 1, or null.
fn runningWrite(source: []const u8) ?usize {
    var names: [64][]const u8 = undefined;
    // The file's own come first: they outlive a function.
    const of_file = privateVectors(source, &names);
    var count: usize = of_file;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        // A function ends at the margin, and its names with it.
        if (std.mem.startsWith(u8, raw, "}")) count = of_file;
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

/// The first line of `source` that writes by a running index into an array that a
/// local structure has (`out.all[count] = one;`), counted from 1, or null.
fn runningField(source: []const u8) ?usize {
    var names: [64][]const u8 = undefined;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        if (std.mem.startsWith(u8, raw, "}")) count = 0;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "var ")) {
            const rest = line["var ".len..];
            const end = std.mem.indexOfAny(u8, rest, ":= ") orelse continue;
            if (count == names.len) continue;
            names[count] = rest[0..end];
            count += 1;
            continue;
        }
        for (names[0..count]) |name| {
            if (!std.mem.startsWith(u8, line, name) or line.len == name.len or line[name.len] != '.') continue;
            var end = name.len;
            while (end < line.len and (isOfAName(line[end]) or line[end] == '.')) end += 1;
            if (writesByIndex(line, line[0..end])) return number;
        }
    }
    return null;
}

/// Puts the names of the vectors that `source` declares outside its functions
/// (`var<private> sides: vec4<f32>;`) into `names`, and says how many they are.
fn privateVectors(source: []const u8, names: *[64][]const u8) usize {
    const starts = "var<private> ";
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (count == names.len or !std.mem.startsWith(u8, line, starts)) continue;
        const rest = line[starts.len..];
        const end = std.mem.indexOfAny(u8, rest, ":= ") orelse continue;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, rest[end..], ":= "), "vec")) continue;
        names[count] = rest[0..end];
        count += 1;
    }
    return count;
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

/// The first line of `source` that adds, takes away or multiplies a whole
/// `vec3<i32>` of a structure it declares, counted from 1, or null.
fn packedSum(source: []const u8) ?usize {
    var fields: [16][]const u8 = undefined;
    var count: usize = 0;
    var inside = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "struct ")) inside = true;
        if (std.mem.startsWith(u8, raw, "}")) inside = false;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!inside or count == fields.len or std.mem.startsWith(u8, line, "//")) continue;
        fields[count] = line[0 .. std.mem.indexOf(u8, line, ": vec3<i32>") orelse continue];
        count += 1;
    }
    lines.reset();
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "//")) continue;
        for (fields[0..count]) |field| if (reckonsWith(line, field)) return number;
    }
    return null;
}

/// Whether `line` reckons with the whole of `<something>.field`, not with a lane of it.
fn reckonsWith(line: []const u8, field: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, field)) |at| {
        from = at + field.len;
        if (at == 0 or line[at - 1] != '.') continue;
        if (from < line.len and (isOfAName(line[from]) or line[from] == '.' or line[from] == '[')) continue;
        const after = std.mem.trimStart(u8, line[from..], " ");
        if (after.len > 0 and std.mem.indexOfScalar(u8, "+-*", after[0]) != null) return true;
        // Back over what it is a field of, as in `frame.pairs[index].number`.
        var start = at;
        while (start > 0 and (isOfAName(line[start - 1]) or std.mem.indexOfScalar(u8, ".[]", line[start - 1]) != null)) start -= 1;
        const before = std.mem.trimEnd(u8, line[0..start], " ");
        if (before.len > 0 and std.mem.indexOfScalar(u8, "+-*", before[before.len - 1]) != null) return true;
    }
    return false;
}

fn isOfAName(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The first line of `source` that names an atomic of a buffer or of a group's memory other than by its address, counted from 1, or null.
fn plainAtomic(source: []const u8) ?usize {
    // Which structure has it, and its name. Of a variable that is one itself, or an array of them, `field` is empty.
    const Atomic = struct { of: []const u8, field: []const u8 };
    var fields: [32]Atomic = undefined;
    var field_count: usize = 0;
    var variables: [32]Atomic = undefined;
    var variable_count: usize = 0;
    var structure: []const u8 = "";
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = codeOf(raw);
        if (std.mem.startsWith(u8, raw, "struct ")) structure = nameAt(raw["struct ".len..]);
        if (std.mem.startsWith(u8, raw, "}")) structure = "";
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        const is_atomic = std.mem.indexOf(u8, line[colon..], "atomic<") != null;
        if (structure.len == 0 or !is_atomic or field_count == fields.len) continue;
        fields[field_count] = .{ .of = structure, .field = nameAt(line) };
        field_count += 1;
    }
    lines.reset();
    while (lines.next()) |raw| {
        const line = codeOf(raw);
        const at = std.mem.indexOf(u8, line, "var<") orelse continue;
        const named = std.mem.trimStart(u8, line[std.mem.indexOfScalarPos(u8, line, at, '>') orelse continue ..][1..], " ");
        const name = nameAt(named);
        if (!std.mem.startsWith(u8, named[name.len..], ": ")) continue;
        const kind = named[name.len + 2 ..];
        if (std.mem.indexOf(u8, kind, "atomic<") != null and variable_count < variables.len) {
            variables[variable_count] = .{ .of = name, .field = "" };
            variable_count += 1;
        }
        for (fields[0..field_count]) |field| {
            if (!std.mem.eql(u8, nameAt(kind), field.of) or variable_count == variables.len) continue;
            variables[variable_count] = .{ .of = name, .field = field.field };
            variable_count += 1;
        }
    }
    lines.reset();
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = codeOf(raw);
        if (std.mem.indexOf(u8, line, "var<") != null) continue;
        for (variables[0..variable_count]) |variable| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, line, from, variable.of)) |at| {
                from = at + variable.of.len;
                if (at > 0 and (isOfAName(line[at - 1]) or std.mem.indexOfScalar(u8, ".&", line[at - 1]) != null)) continue;
                const after = line[from..];
                // One that is declared so has only its name, as a field of another structure.
                if (after.len > 0 and (isOfAName(after[0]) or after[0] == ':')) continue;
                if (variable.field.len == 0) return number;
                if (after.len > 0 and after[0] == '.' and std.mem.eql(u8, nameAt(after[1..]), variable.field)) return number;
            }
        }
    }
    return null;
}

/// The first line of `source` that unpacks what it packs in the same breath, itself or by
/// a function of that file that returns it packed, counted from 1, or null.
fn roundTrip(source: []const u8) ?usize {
    var packers: [32][]const u8 = undefined;
    var count: usize = 0;
    var name: []const u8 = "";
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "fn ")) name = line["fn ".len .. std.mem.indexOfScalar(u8, line, '(') orelse line.len];
        if (count == packers.len or !std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "return pack")) continue;
        packers[count] = name;
        count += 1;
    }
    lines.reset();
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = raw[0 .. std.mem.indexOf(u8, raw, "//") orelse raw.len];
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, "unpack")) |at| {
            const open = std.mem.indexOfScalarPos(u8, line, at, '(') orelse break;
            from = open + 1;
            const inner = line[from..];
            const calls = inner[0 .. std.mem.indexOfScalar(u8, inner, '(') orelse continue];
            if (std.mem.startsWith(u8, calls, "pack")) return number;
            for (packers[0..count]) |packer| if (std.mem.eql(u8, calls, packer)) return number;
        }
    }
    return null;
}

/// The first line of `source` with two operators side by side that WGSL wants parentheses between, counted from 1, or null.
fn unclearOrder(source: []const u8) ?usize {
    // What stands in the expression so far, for each parenthesis that is open.
    const Seen = struct { bits: u8 = 0, other: bool = false, compared: bool = false, shift: bool = false, sum: bool = false, logic: u8 = 0 };
    var open: [64]Seen = @splat(.{});
    var deep: usize = 0;
    // Whether something stands right before that an operator can have on its left. If not it is a sign or an address.
    var left = false;
    var at: usize = 0;
    while (at < source.len) {
        const byte = source[at];
        const next = if (at + 1 < source.len) source[at + 1] else 0;
        const seen = &open[deep];
        if (byte == '/' and next == '/') {
            at = std.mem.indexOfScalarPos(u8, source, at, '\n') orelse source.len;
        } else if (isOfAName(byte) or byte == '.') {
            const from = at;
            while (at < source.len and (isOfAName(source[at]) or source[at] == '.')) at += 1;
            const word = source[from..at];
            left = !std.mem.eql(u8, word, "return");
            if (at < source.len and source[at] == '<' and hasTypes(word)) at = pastTypes(source, at);
        } else if (byte == '(' or byte == '[') {
            deep = @min(deep + 1, open.len - 1);
            open[deep] = .{};
            left = false;
            at += 1;
        } else if (byte == ')' or byte == ']') {
            deep -|= 1;
            left = true;
            at += 1;
        } else if (std.mem.indexOfScalar(u8, ",;:{}", byte) != null or (byte == '=' and next != '=')) {
            seen.* = .{};
            left = false;
            at += 1;
        } else if (std.mem.indexOfScalar(u8, "+-*/%&|^<>=!", byte) == null or !left) {
            at += 1;
        } else {
            const twice = next == byte;
            const compares = (next == '=' and std.mem.indexOfScalar(u8, "<>=!", byte) != null) or (!twice and (byte == '<' or byte == '>'));
            at += if (twice or compares and next == '=') 2 else 1;
            left = false;
            if (at < source.len and source[at] == '=' and !compares) continue; // `+=`: what comes begins anew.
            if (twice and (byte == '&' or byte == '|')) {
                if (seen.bits != 0 or (seen.logic != 0 and seen.logic != byte)) return lineOf(source, at);
                seen.* = .{ .logic = byte };
            } else if (compares) {
                if (seen.bits != 0 or seen.compared) return lineOf(source, at);
                seen.* = .{ .other = true, .compared = true, .logic = seen.logic };
            } else if (byte == '&' or byte == '|' or byte == '^') {
                if (seen.other or seen.logic != 0 or (seen.bits != 0 and seen.bits != byte)) return lineOf(source, at);
                seen.bits = byte;
            } else {
                const shifts = byte == '<' or byte == '>';
                if (seen.bits != 0 or seen.shift or (shifts and seen.sum)) return lineOf(source, at);
                seen.other = true;
                if (shifts) seen.shift = true else seen.sum = true;
            }
        }
    }
    return null;
}

fn lineOf(source: []const u8, at: usize) usize {
    return 1 + std.mem.countScalar(u8, source[0..at], '\n');
}

/// Whether a `<` right after `word` begins a list of types, and compares nothing.
fn hasTypes(word: []const u8) bool {
    for ([_][]const u8{ "vec", "mat", "array", "ptr", "atomic", "var", "bitcast", "texture_" }) |start| if (std.mem.startsWith(u8, word, start)) {
        return std.mem.indexOfScalar(u8, word, '.') == null;
    };
    return false;
}

/// Past the `>` that ends the list of types that begins at `from`.
fn pastTypes(source: []const u8, from: usize) usize {
    var deep: usize = 0;
    for (source[from..], from..) |byte, at| switch (byte) {
        '<' => deep += 1,
        '>' => {
            deep -= 1;
            if (deep == 0) return at + 1;
        },
        else => {},
    };
    return source.len;
}

/// A line without its comment and what is empty around it.
fn codeOf(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw[0 .. std.mem.indexOf(u8, raw, "//") orelse raw.len], " \t\r");
}

/// The name that `text` begins with.
fn nameAt(text: []const u8) []const u8 {
    for (text, 0..) |byte, at| if (!isOfAName(byte)) return text[0..at];
    return text;
}

test "no shader writes a lane of a local vector or a local structure's array by a running index, nor adds up a structure's whole vec3<i32>, nor reads an atomic plainly, nor lacks parentheses a browser wants, nor rounds by packing" {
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
        if (runningField(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: writes into a local structure's array by a running index; use a plain `if` (this file says why)\n", .{ shader_dir, entry.path, line });
        }
        if (packedSum(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: reckons with a structure's whole vec3<i32>; take it lane by lane (this file says why)\n", .{ shader_dir, entry.path, line });
        }
        if (plainAtomic(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: reads an atomic without its function; use atomicLoad (this file says why)\n", .{ shader_dir, entry.path, line });
        }
        if (unclearOrder(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: two operators WGSL wants parentheses between, as in `(place / 2u) & one`; no browser takes the shader without (this file says why)\n", .{ shader_dir, entry.path, line });
        }
        if (roundTrip(source)) |line| {
            wrong += 1;
            std.debug.print("{s}/{s}:{d}: rounds a number by packing and unpacking it; round its bits as `kept_halves` in sun_blocks.wgsl does (this file says why)\n", .{ shader_dir, entry.path, line });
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
    // One that belongs to the file, in its second function.
    try std.testing.expectEqual(@as(?usize, 5), runningWrite("var<private> sides: vec4<f32>;\nfn f() {\n}\nfn g() {\n    sides[side] += 1.0;\n}"));
    try std.testing.expectEqual(@as(?usize, null), runningWrite("var<private> sides: array<f32, 4>;\nfn f() {\n    sides[side] += 1.0;\n}"));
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

test "the scan knows the line Direct3D refused, and what is fine" {
    const refused =
        \\fn picks() -> Picks {
        \\    var out: Picks;
        \\    for (var number = 0; number < 4; number++) {
        \\        out.all[out.count] = other;
        \\        out.count++;
        \\    }
        \\    return out;
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, 4), runningField(refused));
    const fine =
        \\fn picks() -> Picks {
        \\    var out: Picks;
        \\    out.all[1] = out.all[held];
        \\    // out.all[held] = other;
        \\    return out;
        \\}
        \\fn later() {
        \\    out.all[held] = other;
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), runningField(fine));
}

test "the scan knows the line Metal refused, and what is fine" {
    const refused =
        \\struct Pair {
        \\    // The first one's place.
        \\    number: vec3<i32>,
        \\    level: u32,
        \\};
        \\fn place(pair: Pair, second: u32) -> vec3<f32> {
        \\    return vec3<f32>(pair.number + vec3<i32>(i32(second), 0, 0));
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, 7), packedSum(refused));
    const declared = "struct Pair {\n    number: vec3<i32>,\n}\n";
    try std.testing.expectEqual(@as(?usize, 4), packedSum(declared ++ "let far = step * pairs[index].number;"));
    try std.testing.expectEqual(@as(?usize, 4), packedSum(declared ++ "let back = -pair.number;"));
    const fine =
        \\struct Pair {
        \\    number: vec3<i32>,
        \\    numbered: vec3<u32>,
        \\}
        \\fn place(pair: Pair, number: vec3<i32>) -> vec3<f32> {
        \\    let next = pair.number.x + 1;
        \\    let last = 1 - pair.number[2];
        \\    let whole = number + vec3<i32>(1);
        \\    let other = pair.numbered + vec3<u32>(1u);
        \\    // pair.number + number
        \\    return vec3<f32>(f32(next + last), vec2<f32>(pair.number.yz));
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), packedSum(fine));
}

test "the scan knows the line a browser refuses, and what is fine" {
    const declared =
        \\struct Found {
        \\    count: atomic<u32>,
        \\    // How many of them.
        \\    rays: atomic<u32>,
        \\    turn: u32,
        \\};
        \\@group(1) @binding(3) var<storage, read_write> found: Found;
        \\var<workgroup> marks: array<atomic<u32>, 8>;
        \\
    ;
    try std.testing.expectEqual(@as(?usize, 9), plainAtomic(declared ++ "let head = vec2<u32>(atomicLoad(&found.count), found.rays);"));
    try std.testing.expectEqual(@as(?usize, 9), plainAtomic(declared ++ "found.count = 0u;"));
    try std.testing.expectEqual(@as(?usize, 9), plainAtomic(declared ++ "let one = marks[1];"));
    const fine =
        \\struct View {
        \\    marks: u32,
        \\}
        \\fn all(picks: Picks) -> u32 {
        \\    atomicOr(&marks[1], 4u);
        \\    // Before that found.rays was read.
        \\    let turn = found.turn + picks.count + picks.found.rays + found_before.rays;
        \\    return atomicAdd(&found.count, turn) + atomicLoad(&found.rays); // not found.rays
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), plainAtomic(declared ++ fine));
}

test "the scan knows a number that is packed and unpacked at once, and what is fine" {
    try std.testing.expectEqual(@as(?usize, 1), roundTrip("let coarse = unpack2x16float(pack2x16float(vec2<f32>(depth, 0.0))).x;"));
    const by_a_function =
        \\fn kept(slope: vec2<f32>) -> u32 {
        \\    return pack2x16float(slope);
        \\}
        \\fn first() {
        \\    let slope = unpack2x16float(kept(wanted)) / 2.0;
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, 5), roundTrip(by_a_function));
    const fine =
        \\fn kept(slope: vec2<f32>) -> u32 {
        \\    return pack2x16float(slope);
        \\}
        \\fn first() {
        \\    slopes[0] = kept(wanted);
        \\    let slope = unpack2x16float(slopes[first(at)]);
        \\    // unpack2x16float(pack2x16float(slope))
        \\    let two = unpack4x8unorm(texel).xy + unpack2x16float(more).x;
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), roundTrip(fine));
}

test "the scan knows an order of operators that a browser refuses, and what is fine" {
    for ([_][]const u8{
        "let four = vec2<u32>(position.xy) / 2u & vec2<u32>(1u);",
        "let four = one & two / 2u;",
        "let some = one & two | three;",
        "if (flags & 1u == 0u) {",
        "let word = first + second << 8u;",
        "let word = first << 8u + second;",
        "if (one && two || three) {",
        "if (one < two == three) {",
        "if (one & two && three) {",
        "if (one || two | three) {",
    }) |refused| {
        errdefer std.debug.print("\"{s}\"\n", .{refused});
        try std.testing.expectEqual(@as(?usize, 1), unclearOrder(refused));
    }
    // On the line where it is, also past a comment, and over more than one line.
    try std.testing.expectEqual(@as(?usize, 3), unclearOrder("// a & b + c\nlet sum = one\n    & two + three;"));
    const fine =
        \\@group(1) @binding(3) var<storage, read_write> found: array<atomic<u32>, 8>;
        \\fn all(place: ptr<function, vec2<u32>>, one: u32) -> bool {
        \\    let four = (vec2<u32>(position.xy) / 2u) & vec2<u32>(1u);
        \\    let three = one | two | (four.x << 8u);
        \\    let bits = -1 * (one & ~two) + *place;
        \\    word |= one << 2u;
        \\    atomicOr(&found[one + 1u], one & 3u);
        \\    for (var i = 0u; i < one - 1u && (one & 1u) != 0u; i++) { }
        \\    return one << 2u < two + 1u && (!three || (one ^ two) == 0u);
        \\}
    ;
    try std.testing.expectEqual(@as(?usize, null), unclearOrder(fine));
}
