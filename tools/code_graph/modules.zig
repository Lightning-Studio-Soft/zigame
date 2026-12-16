//! The modules build.zig makes from this checkout's own files, so an
//! `@import("zigame")` counts as an import of the file behind it:
//!
//!   const engine_mod = b.addModule("zigame", .{ .root_source_file = b.path("src/engine.zig"), … });
//!   fixtures_mod.addImport("zigame_core", core_mod);
//!
//! Read from build.zig's text: `b.addModule("name", …)` and
//! `x.addImport("name", var)` where `var` is a `b.createModule` or
//! `b.addModule` with a `.root_source_file = b.path("…")`. A module made
//! some other way (a dependency's, a generated file) is not one of ours.
const std = @import("std");
const cli = @import("cli.zig");

pub const Module = struct {
    /// As `@import` names it.
    name: []const u8,
    /// The root file, from the checkout's root.
    path: []const u8,
    /// Where build.zig names it.
    line: u32,
};

pub fn list(ctx: cli.Context) ![]const Module {
    const text = ctx.readText("build.zig") orelse return &.{};
    return parse(ctx.arena, text);
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) ![]const Module {
    var out: std.ArrayList(Module) = .empty;
    // `const x_mod = b.createModule(.{` / `b.addModule("name", .{`: the
    // variable and the root file of each.
    var vars: std.StringHashMapUnmanaged([]const u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "Module(")) |pos| : (at = pos + 1) {
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..pos], '\n')) |nl| nl + 1 else 0;
        const before = text[line_start..pos];
        const is_add = std.mem.endsWith(u8, before, ".add");
        if (!is_add and !std.mem.endsWith(u8, before, ".create")) continue;
        // The call's own text: up to its `})`.
        const end = std.mem.indexOfPos(u8, text, pos, "})") orelse text.len;
        const call = text[pos..end];
        const key = ".root_source_file = b.path(\"";
        const root_at = std.mem.indexOf(u8, call, key) orelse continue;
        const path_start = root_at + key.len;
        const path_end = std.mem.indexOfScalarPos(u8, call, path_start, '"') orelse continue;
        const path = call[path_start..path_end];
        if (std.mem.indexOf(u8, before, "const ")) |c| {
            const after = before[c + "const ".len ..];
            if (std.mem.indexOfScalar(u8, after, '=')) |eq| try vars.put(arena, std.mem.trim(u8, after[0..eq], " "), path);
        }
        if (is_add) {
            const name_start = pos + "Module(\"".len;
            if (name_start <= text.len and text[name_start - 1] == '"') {
                if (std.mem.indexOfScalarPos(u8, text, name_start, '"')) |name_end| try add(arena, &out, text[name_start..name_end], path, lineOf(text, pos));
            }
        }
    }
    // `x.addImport("name", var)`.
    at = 0;
    const key = ".addImport(\"";
    while (std.mem.indexOfPos(u8, text, at, key)) |pos| : (at = pos + 1) {
        const name_start = pos + key.len;
        const name_end = std.mem.indexOfScalarPos(u8, text, name_start, '"') orelse continue;
        const close = std.mem.indexOfScalarPos(u8, text, name_end, ')') orelse continue;
        const var_name = std.mem.trim(u8, text[name_end + 1 .. close], " ,\n\t");
        const path = vars.get(var_name) orelse continue;
        try add(arena, &out, text[name_start..name_end], path, lineOf(text, pos));
    }
    return out.items;
}

fn add(arena: std.mem.Allocator, out: *std.ArrayList(Module), name: []const u8, path: []const u8, line: u32) !void {
    for (out.items) |m| {
        if (std.mem.eql(u8, m.name, name) and std.mem.eql(u8, m.path, path)) return;
    }
    try out.append(arena, .{ .name = name, .path = path, .line = line });
}

fn lineOf(text: []const u8, offset: usize) u32 {
    return @intCast(std.mem.count(u8, text[0..offset], "\n") + 1);
}
