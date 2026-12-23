//! **The module a custom material is compiled as** (docs/RENDERING.md ->
//! "Custom materials"): the engine's shaders, the project's file after them,
//! and the entry points that call its `surface`.
//!
//! **What a file may call its own never shrinks.** WGSL has one namespace, so a
//! function we add to `pbr.wgsl` would collide with a project's own of that
//! name, in a file that compiled until then. So the two never meet: `compose`
//! calls one of them something else, in the text of that one module. Nobody who
//! adds to the engine's shaders has to think of it.
//!
//! Only what the first release of this major version had is refused, as it was
//! then: `project/shader_check.zig` says so with the line, before any compiler
//! sees the file. What a file may call is held to each release by
//! `surface/shader_names.zig`.
const std = @import("std");
const shader_check = @import("../project/shader_check.zig");
const wgsl = @import("wgsl.zig");

const Allocator = std.mem.Allocator;

/// The engine's part ahead of the file, for a mesh that is not skinned.
pub const custom_prefix = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++ @embedFile("../shaders/custom_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ "\n";
/// The same for a skinned one.
pub const custom_skin_prefix = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/vertex_io_skin.wgsl") ++ @embedFile("../shaders/standard_skin_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ "\n";
/// What comes after the file.
pub const custom_suffix = @embedFile("../shaders/custom_material.wgsl");

/// The engine's part of a module, on both sides of the file.
pub const Engine = struct {
    before: []const u8,
    after: []const u8,

    pub fn of(skinned: bool) Engine {
        return .{ .before = if (skinned) custom_skin_prefix else custom_prefix, .after = custom_suffix };
    }
};

/// The text the compiler gets for a project's `source`. Caller frees.
pub fn compose(allocator: Allocator, source: []const u8, skinned: bool) error{OutOfMemory}![]u8 {
    return composeWith(allocator, .of(skinned), source);
}

pub fn composeWith(allocator: Allocator, engine: Engine, source: []const u8) error{OutOfMemory}![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var in_engine: std.ArrayList(wgsl.Rename) = .empty;
    var in_file: std.ArrayList(wgsl.Rename) = .empty;
    var ahead: []const u8 = "";
    const names = try clashes(arena, engine, source);
    for (names.keys(), names.values()) |name, gives| {
        const renames = switch (gives) {
            .nobody => continue,
            .engine => &in_engine,
            .file => &in_file,
        };
        if (ahead.len == 0) ahead = try unusedPrefix(arena, &.{ engine.before, source, engine.after });
        try renames.append(arena, .{ .from = name, .to = try std.mem.concat(arena, u8, &.{ ahead, name }) });
    }

    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, engine.before.len + source.len + engine.after.len + 256);
    errdefer out.deinit();
    write(&out.writer, engine, source, in_engine.items, in_file.items) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(writer: *std.Io.Writer, engine: Engine, source: []const u8, in_engine: []const wgsl.Rename, in_file: []const wgsl.Rename) std.Io.Writer.Error!void {
    try writePart(writer, engine.before, in_engine);
    try writePart(writer, source, in_file);
    try writer.writeByte('\n');
    try writePart(writer, engine.after, in_engine);
}

fn writePart(writer: *std.Io.Writer, text: []const u8, renames: []const wgsl.Rename) std.Io.Writer.Error!void {
    if (renames.len == 0) return writer.writeAll(text);
    try wgsl.writeRenamed(writer, text, renames);
}

/// Whose word is changed for a name of the file's to be the file's alone.
const Gives = enum { nobody, engine, file };

/// The names `source` declares, each with who has to give way.
///
/// The engine does, so that the file stays what its author wrote. But not where
/// it can't: a pipeline finds an entry point and an `override` by their names,
/// and a function of WGSL's own has no other (`const step = 0.1;` in a file,
/// and a `step(a, b)` that the engine's text did not use before).
fn clashes(arena: Allocator, engine: Engine, source: []const u8) error{OutOfMemory}!std.StringArrayHashMapUnmanaged(Gives) {
    var names: std.StringArrayHashMapUnmanaged(Gives) = .empty;
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = source } };
    while (declared.next()) |own| try names.put(arena, own.name, .nobody);
    // The one the engine's part calls.
    _ = names.swapRemove(shader_check.entry_point);

    for ([_][]const u8{ engine.before, engine.after }) |text| {
        var engines: wgsl.Declarations = .{ .tokens = .{ .text = text } };
        while (engines.next()) |each| {
            const gives = names.getPtr(each.name) orelse continue;
            gives.* = switch (each.kind) {
                .entry_point, .override => .file,
                .function, .structure, .constant, .variable, .alias => .engine,
            };
        }
    }
    for ([_][]const u8{ engine.before, engine.after }) |text| {
        var tokens: wgsl.Tokens = .{ .text = text };
        var before = tokens.peek();
        while (true) {
            const token = tokens.next();
            defer before = token;
            if (token.kind == .end) break;
            if (token.kind != .word or before.is("@") or !tokens.peek().is("(")) continue;
            const gives = names.getPtr(token.text) orelse continue;
            if (gives.* == .nobody) gives.* = .file;
        }
    }
    return names;
}

/// What goes ahead of a name to make another that is no one's: `zg1_`, or the
/// next number where one of `texts` has a word with that in it.
fn unusedPrefix(arena: Allocator, texts: []const []const u8) error{OutOfMemory}![]const u8 {
    const start = "zg";
    var used: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (texts) |text| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, start)) |found| {
            at = found + start.len;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
            const number = std.fmt.parseInt(u32, text[found + start.len .. at], 10) catch continue;
            try used.put(arena, number, {});
        }
    }
    var number: u32 = 1;
    while (used.contains(number)) number += 1;
    return std.fmt.allocPrint(arena, start ++ "{d}_", .{number});
}

/// The line IN THE PROJECT'S FILE a compiler message points at, or null.
/// naga writes positions as `wgsl:<line>:<column>` into the composed module.
pub fn errorLine(message: []const u8, skinned: bool) ?usize {
    const marker = "wgsl:";
    const at = std.mem.indexOf(u8, message, marker) orelse return null;
    var end = at + marker.len;
    while (end < message.len and std.ascii.isDigit(message[end])) end += 1;
    const module_line = std.fmt.parseInt(usize, message[at + marker.len .. end], 10) catch return null;
    const before = std.mem.count(u8, Engine.of(skinned).before, "\n");
    if (module_line <= before) return null;
    return module_line - before;
}

test {
    _ = @import("custom_module_tests.zig");
}
