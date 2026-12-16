//! The contract a custom WGSL material keeps (docs/RENDERING.md → "Custom
//! materials"), checked without a GPU: what `zigame check` can say about
//! `assets/shaders/<name>.wgsl` before any compiler sees it.
//!
//! A custom material is ONE function the engine calls from its own fragment
//! entry point:
//!
//! ```wgsl
//! fn surface(in: Surface) -> vec4<f32> { ... }
//! ```
//!
//! The engine's part of the module — the scene bindings, the lights, the
//! shadow and environment functions, the `Surface` struct and the entry
//! points — is concatenated ahead of the file, so the file may call
//! `pbr_lighting(in)`, `direct_light(in)` and everything `pbr.wgsl` defines,
//! and may declare its own helper functions and constants. It may **not**
//! declare bindings (`@group`), entry points (`@vertex`, `@fragment`,
//! `@compute`) or the engine's names (`Surface`, `VertexOut`, `fs_main`,
//! `vs_main`): those are the engine's, and a second definition is a compile
//! error the person would only see at render time.
//!
//! `check` finds the first breach with its line; the compiler's own errors
//! (a typo, a type mismatch) come from the renderer, which logs
//! `<file>:<line>: <message>` once and draws the surface magenta.
const std = @import("std");

/// The largest shader file read.
pub const max_bytes: usize = 256 * 1024;

/// The function a custom material must define.
pub const entry_point = "surface";

/// What a breach is, in the words `zigame check` prints.
pub const Finding = struct {
    /// 1-based line, 0 when the whole file is the problem.
    line: usize,
    message: []const u8,
};

/// Names the engine defines in the module ahead of the file.
const reserved_names = [_][]const u8{ "fn fs_main", "fn fs_main_hdr", "fn vs_main", "fn fs_custom", "fn fs_custom_hdr", "struct Surface", "struct VertexOut", "struct VertexIn", "fn shade(", "fn zg_surface" };

/// Attributes the file may not use: the engine owns the bindings and the entry points.
const forbidden_attributes = [_]struct { text: []const u8, message: []const u8 }{
    .{ .text = "@group(", .message = "a custom material may not declare bindings (@group): the scene, the lights and the material maps are bound by the engine" },
    .{ .text = "@vertex", .message = "a custom material has no entry points of its own (@vertex): write fn surface(in: Surface) -> vec4<f32>" },
    .{ .text = "@fragment", .message = "a custom material has no entry points of its own (@fragment): write fn surface(in: Surface) -> vec4<f32>" },
    .{ .text = "@compute", .message = "a custom material has no entry points of its own (@compute): write fn surface(in: Surface) -> vec4<f32>" },
};

/// The first breach of the contract in `source`, or null when it keeps it.
pub fn check(source: []const u8) ?Finding {
    if (source.len > max_bytes) return .{ .line = 0, .message = "the shader is larger than 256 KiB" };
    if (source.len == 0) return .{ .line = 0, .message = "the shader is empty: write fn surface(in: Surface) -> vec4<f32>" };
    var found_surface = false;
    var depth: i64 = 0;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        line_number += 1;
        const line = stripComment(raw);
        for (forbidden_attributes) |forbidden| {
            if (std.mem.indexOf(u8, line, forbidden.text) != null) return .{ .line = line_number, .message = forbidden.message };
        }
        for (reserved_names) |name| {
            if (std.mem.indexOf(u8, line, name) != null) return .{ .line = line_number, .message = "this name is the engine's (it is defined ahead of the file): choose another" };
        }
        if (declaresSurface(line)) found_surface = true;
        for (line) |byte| {
            if (byte == '{') depth += 1;
            if (byte == '}') depth -= 1;
            if (depth < 0) return .{ .line = line_number, .message = "a closing brace with nothing open" };
        }
    }
    if (depth != 0) return .{ .line = line_number, .message = "unbalanced braces: the file ends inside a block" };
    if (!found_surface) return .{ .line = 0, .message = "no fn surface(in: Surface) -> vec4<f32>: the function the engine calls to shade a pixel" };
    return null;
}

/// Whether `line` declares `fn surface(`, allowing any spacing.
fn declaresSurface(line: []const u8) bool {
    const at = std.mem.indexOf(u8, line, "fn ") orelse return false;
    const rest = std.mem.trimStart(u8, line[at + 3 ..], " \t");
    if (!std.mem.startsWith(u8, rest, entry_point)) return false;
    const after = std.mem.trimStart(u8, rest[entry_point.len..], " \t");
    return after.len > 0 and after[0] == '(';
}

/// `line` up to a `//` comment.
fn stripComment(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, "//") orelse return line;
    return line[0..at];
}

test {
    _ = @import("shader_check_tests.zig");
}
