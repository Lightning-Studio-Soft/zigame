//! The contract a custom WGSL material keeps (docs/RENDERING.md → "Custom
//! materials"), checked without a GPU: what `zigame check` can say about
//! `assets/shaders/<name>.wgsl` before any compiler sees it.
//!
//! A custom material defines surface and may opt into screen-space reflections:
//!
//! ```wgsl
//! fn surface(in: Surface) -> vec4<f32> { ... }
//! fn mirror(in: Surface) -> Mirror { ... } // optional
//! ```
//!
//! The engine's part of the module — the scene bindings, the lights, the
//! shadow and environment functions, the `Surface` struct and the entry
//! points — is concatenated ahead of the file, so the file may call
//! `pbr_lighting(in)`, `direct_light(in)` and everything `pbr.wgsl` defines,
//! and may declare its own helper functions and constants. It may **not**
//! declare bindings (`@group`), entry points (`@vertex`, `@fragment`,
//! `@compute`) or a name of the engine's (`Surface`, `PI`, `fog_factor`): a
//! second definition is a compile error the person would only see at render
//! time.
//!
//! **Which names those are never grows**: only what the first release of this
//! major version had. A file that compiled then compiles in every later one, so
//! a name the engine got since is the file's to take (`gpu/custom_module.zig`).
//!
//! `check` finds the first breach with its line; the compiler's own errors
//! (a typo, a type mismatch) come from the renderer, which logs
//! `<file>:<line>: <message>` once and draws the surface magenta.
const std = @import("std");
const releases = @import("../surface/releases.zig");
const shader_steps = @import("../gpu/shader_steps.zig");
const wgsl = @import("../gpu/wgsl.zig");

/// The largest shader file read.
pub const max_bytes: usize = 256 * 1024;

/// The function a custom material must define.
pub const entry_point = "surface";

/// Only this signature opts in. A shader may already have its own mirror
/// helper or declare its own Mirror type, even after the function.
pub fn hasMirror(file: []const u8) bool {
    if (std.mem.indexOf(u8, file, "mirror") == null) return false;
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = wgsl.withoutByteOrderMark(file) } };
    var found = false;
    while (declared.next()) |each| {
        if (std.mem.eql(u8, each.name, "Mirror")) return false;
        if (each.kind != .function or !std.mem.eql(u8, each.name, "mirror")) continue;
        var tokens: wgsl.Tokens = .{ .text = each.detail };
        if (!tokens.next().is("(") or tokens.next().kind != .word or !tokens.next().is(":") or !tokens.next().is("Surface")) return false;
        if (tokens.peek().is(",")) _ = tokens.next();
        found = tokens.next().is(")") and tokens.next().is("-") and tokens.next().is(">") and tokens.next().is("Mirror") and tokens.next().kind == .end;
    }
    return found;
}

/// What a breach is, in the words `zigame check` prints.
pub const Finding = struct {
    /// 1-based line, 0 when the whole file is the problem.
    line: usize,
    /// The word of the file the message is about, or empty.
    word: []const u8 = "",
    message: []const u8,

    pub fn format(self: Finding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.word.len != 0) try writer.print("`{s}` ", .{self.word});
        try writer.writeAll(self.message);
    }
};

/// Attributes the file may not use: the engine owns the bindings and the entry points.
const forbidden_attributes = [_]struct { text: []const u8, message: []const u8 }{
    .{ .text = "@group(", .message = "a custom material may not declare bindings (@group): the scene, the lights and the material maps are bound by the engine" },
    .{ .text = "@vertex", .message = "a custom material has no entry points of its own (@vertex)" ++ signatures },
    .{ .text = "@fragment", .message = "a custom material has no entry points of its own (@fragment)" ++ signatures },
    .{ .text = "@compute", .message = "a custom material has no entry points of its own (@compute)" ++ signatures },
};

const signatures = ". Write fn surface(in: Surface) -> vec4<f32> and optionally fn mirror(in: Surface) -> Mirror";

/// The first breach of the contract in `file`, or null when it keeps it.
pub fn check(file: []const u8) ?Finding {
    const source = wgsl.withoutByteOrderMark(file);
    if (source.len > max_bytes) return .{ .line = 0, .message = "the shader is larger than 256 KiB" };
    if (source.len == 0) return .{ .line = 0, .message = "the shader is empty" ++ signatures };
    var found_surface = false;
    const taken = firstTaken(source, &found_surface);
    var depth: i64 = 0;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        line_number += 1;
        const line = stripComment(raw);
        for (forbidden_attributes) |forbidden| {
            if (std.mem.indexOf(u8, line, forbidden.text) != null) return .{ .line = line_number, .message = forbidden.message };
        }
        if (taken) |finding| if (finding.line == line_number) return finding;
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

/// The first name `source` declares that is the engine's.
fn firstTaken(source: []const u8, found_surface: *bool) ?Finding {
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = source } };
    while (declared.next()) |each| {
        if (each.kind == .function and std.mem.eql(u8, each.name, entry_point)) found_surface.* = true;
        if (!isEngines(each.name)) continue;
        return .{ .line = wgsl.lineAt(source, each.at), .word = each.name, .message = "is a name of the engine's (it is defined ahead of the file): choose another" };
    }
    return null;
}

/// Whether a file that declares `name` has never compiled. Where this says no,
/// `gpu/custom_module.zig` sees to it that the file does.
pub fn isEngines(name: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, releases.first_shader_names, '\n');
    while (lines.next()) |line| {
        const end = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
        if (std.mem.eql(u8, line["shader ".len..end], name)) return true;
    }
    return false;
}

/// `line` up to a `//` comment.
fn stripComment(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, "//") orelse return line;
    return line[0..at];
}

/// The project's screen shader has one entry in the engine's fragment stage.
/// Read tokens so spaces, line breaks and nested comments cannot hide a binding.
pub fn checkScreen(file: []const u8) ?Finding {
    const source = wgsl.withoutByteOrderMark(file);
    if (source.len > max_bytes) return .{ .line = 1, .message = "the shader is larger than 256 KiB" };
    // The compiler ends a line at these, and an editor shows nothing: what stands behind one in a comment runs.
    // Spelled in bytes: in a string they'd be words of zigame's own that no font has a letter for.
    for ([_][]const u8{ &.{ 0xc2, 0x85 }, &.{ 0xe2, 0x80, 0xa8 }, &.{ 0xe2, 0x80, 0xa9 } }) |line_break| if (std.mem.indexOf(u8, source, line_break)) |at|
        return .{ .line = wgsl.lineAt(source, at), .message = "a line break that no editor shows (U+0085, U+2028 or U+2029): take it out" };
    const signature = "write fn screen(in: Screen) -> vec3<f32>";
    var tokens: wgsl.Tokens = .{ .text = source };
    var found = false;
    var depth: usize = 0;
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) break;
        if (token.is("@")) {
            const attribute = tokens.peek();
            if (attribute.is("group") or attribute.is("binding"))
                return .{ .line = wgsl.lineAt(source, token.at), .message = "the engine binds the screen textures and uniforms" };
            if (attribute.is("vertex") or attribute.is("fragment") or attribute.is("compute"))
                return .{ .line = wgsl.lineAt(source, token.at), .message = "a screen shader has no entry points of its own: " ++ signature };
        }
        // Set back in a loop, it would never leave that.
        if (token.is(shader_steps.counter)) return .{ .line = wgsl.lineAt(source, token.at), .word = token.text, .message = "is a name of the engine's: choose another" };
        if (depth == 0 and token.is("fn") and tokens.peek().is("screen")) {
            if (found or !screenSignature(tokens))
                return .{ .line = wgsl.lineAt(source, token.at), .message = signature ++ " once" };
            found = true;
        }
        if (token.is("{")) depth += 1;
        if (token.is("}")) {
            if (depth == 0) return .{ .line = wgsl.lineAt(source, token.at), .message = "a closing brace with nothing open" };
            depth -= 1;
        }
    }
    if (depth != 0) return .{ .line = wgsl.lineAt(source, source.len), .message = "unbalanced braces: the file ends inside a block" };
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = source } };
    while (declared.next()) |each| {
        for ([_][]const u8{ "Screen", "scene", "env", "screen_color", "screen_distance", "screen_normal", "shader_texture1", "shader_texture2", "shader_sampler" }) |name| {
            if (std.mem.eql(u8, each.name, name))
                return .{ .line = wgsl.lineAt(source, each.at), .word = each.name, .message = "is a name of the engine's: choose another" };
        }
    }
    if (!found) return .{ .line = 1, .message = "no screen function: " ++ signature };
    return null;
}

fn screenSignature(start: wgsl.Tokens) bool {
    var tokens = start;
    _ = tokens.next();
    if (!tokens.next().is("(") or tokens.next().kind != .word or !tokens.next().is(":") or !tokens.next().is("Screen")) return false;
    if (tokens.peek().is(",")) _ = tokens.next();
    if (!tokens.next().is(")") or !tokens.next().is("-") or !tokens.next().is(">")) return false;
    const result = tokens.next();
    if (!result.is("vec3f") and !(result.is("vec3") and tokens.next().is("<") and tokens.next().is("f32") and tokens.next().is(">"))) return false;
    return tokens.next().is("{");
}

test {
    _ = @import("shader_check_tests.zig");
}
