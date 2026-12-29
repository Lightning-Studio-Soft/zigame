//! **What a project's shader can name of the engine's** (docs/RENDERING.md ->
//! "Custom materials"), as lines of the public surface (`surface.zig`):
//!
//!     shader light_radiance  kind=fn  parameters=(GpuLight, vec3<f32>)  result=vec3<f32>
//!     shader Surface  kind=struct
//!     shader Surface.uv  type=vec2<f32>
//!     shader GpuLight  kind=struct  fields=(direction_kind, color_intensity, position_range, params)
//!     shader scene  kind=var  type=SceneUniforms
//!
//! They come from the text such a shader is compiled with
//! (`gpu/custom_module.zig`), so a function that is gone, or that takes another
//! thing, is a failed test and not a magenta surface in a finished game.
//!
//! A parameter's name and a constant's value aren't here: no shader names the
//! one, and the other may be tuned. Nor is what no project's shader can use: an
//! entry point, and what only one of the two modules has (a skinned mesh's
//! joints), as the vertex stage alone sees it.
const std = @import("std");
const custom_module = @import("../gpu/custom_module.zig");
const wgsl = @import("../gpu/wgsl.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// What only the vertex stage is handed, in both modules: it changes with what
/// a mesh's vertices hold.
const vertex_stage = [_][]const u8{"VertexIn"};

/// **A structure may gain fields, but not one of these.** The engine binds the
/// others or hands them over filled (`scene`, `env`, `Surface`, `Shaded`,
/// `Maps`), and a shader reads them, or changes a copy, by name. One of these a
/// shader has a reason to make itself, whole: `calculate_light_pbr(GpuLight(a,
/// b, c, d), …)`, for a light of its own. With one more field that line no
/// longer compiles, so each of its fields says it must be given
/// (`compare.zig`: a new one that must be given breaks). With two of one type
/// changed about, it compiles and lights with the wrong numbers, so the
/// structure's own line says their order.
const made_by_shaders = [_][]const u8{ "GpuLight", "Mirror" };

pub const Error = Allocator.Error || Writer.Error;

/// What the docs give a camera's screen shader (docs/RENDERING.md -> "Screen
/// shaders") besides the scene's names, which a material has too. The other
/// names of `custom_screen.wgsl` are how the engine makes these.
const of_a_screen = [_][]const u8{ "Screen", "screen_color", "screen_distance", "screen_normal", "shader_texture1", "shader_texture2", "shader_sampler" };

/// This engine's lines.
pub fn write(arena: Allocator, writer: *Writer) Error!void {
    try writeOf(arena, writer, &.{
        custom_module.custom_prefix ++ custom_module.custom_suffix,
        custom_module.custom_skin_prefix ++ custom_module.custom_suffix,
    });
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = @embedFile("../shaders/custom_screen.wgsl") } };
    while (declared.next()) |each| if (isOneOf(&of_a_screen, each.name)) try writeLines(writer, each);
    // Only opt-in modules have this constructor. Keep its argument order too.
    try writeOf(arena, writer, &.{custom_module.mirror_source});
}

/// The lines of what every one of `modules` declares.
pub fn writeOf(arena: Allocator, writer: *Writer, modules: []const []const u8) Error!void {
    var found: std.StringHashMapUnmanaged(usize) = .empty;
    for (modules) |module| {
        var declared: wgsl.Declarations = .{ .tokens = .{ .text = module } };
        while (declared.next()) |each| {
            const count = try found.getOrPutValue(arena, each.name, 0);
            count.value_ptr.* += 1;
        }
    }
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = modules[0] } };
    while (declared.next()) |each| {
        if (found.get(each.name) != modules.len or isOneOf(&vertex_stage, each.name)) continue;
        try writeLines(writer, each);
    }
}

fn writeLines(writer: *Writer, each: wgsl.Declaration) Writer.Error!void {
    var tokens: wgsl.Tokens = .{ .text = each.detail };
    switch (each.kind) {
        .entry_point => {},
        .function => {
            try writer.print("shader {s}\tkind=fn\tparameters=(", .{each.name});
            _ = tokens.next();
            var count: usize = 0;
            while (nextName(&tokens)) |_| : (count += 1) {
                if (count != 0) try writer.writeAll(", ");
                try writeType(writer, &tokens);
            }
            try writer.writeAll(")\tresult=");
            // `-> vec3<f32>`, or nothing at all.
            if (tokens.next().is("-") and tokens.next().is(">")) try writeType(writer, &tokens) else try writer.writeAll("nothing");
            try writer.writeByte('\n');
        },
        .structure => {
            try writer.print("shader {s}\tkind=struct", .{each.name});
            if (isOneOf(&made_by_shaders, each.name)) try writeOrder(writer, tokens);
            try writer.writeByte('\n');
            while (nextName(&tokens)) |member| {
                try writer.print("shader {s}.{s}\ttype=", .{ each.name, member });
                try writeType(writer, &tokens);
                try writer.writeAll(if (isOneOf(&made_by_shaders, each.name)) "\trequired=true\n" else "\n");
            }
        },
        .constant, .override, .variable, .alias => |kind| {
            try writer.print("shader {s}\tkind={s}", .{ each.name, switch (kind) {
                .constant => "const",
                .override => "override",
                .variable => "var",
                else => "alias",
            } });
            // `: f32 = 1.0`, or `= vec3<f32>` for an alias. A constant may leave its type out.
            const mark = tokens.next();
            if (mark.is(":") or (kind == .alias and mark.is("="))) {
                try writer.writeAll("\ttype=");
                try writeType(writer, &tokens);
            }
            try writer.writeByte('\n');
        },
    }
}

/// The names of a structure's fields as they stand in it.
fn writeOrder(writer: *Writer, structure: wgsl.Tokens) Writer.Error!void {
    var tokens = structure;
    try writer.writeAll("\tfields=(");
    var count: usize = 0;
    while (nextName(&tokens)) |member| : (count += 1) {
        if (count != 0) try writer.writeAll(", ");
        try writer.writeAll(member);
    }
    try writer.writeByte(')');
}

/// The next `name:` of a list of parameters or members, its attributes passed
/// over. Null where the list ends.
fn nextName(tokens: *wgsl.Tokens) ?[]const u8 {
    while (true) {
        const token = tokens.next();
        if (token.kind == .end or token.is(")")) return null;
        if (token.is("@")) {
            _ = tokens.next();
            if (!tokens.peek().is("(")) continue;
            _ = tokens.next();
            _ = tokens.skipPast("(", ")");
        } else if (token.kind == .word and tokens.peek().is(":")) {
            _ = tokens.next();
            return token.text;
        }
    }
}

/// The type that begins here, without blanks and with its long name: `vec3f`
/// is `vec3<f32>`, so writing it the other way is no change.
fn writeType(writer: *Writer, tokens: *wgsl.Tokens) Writer.Error!void {
    var depth: usize = 0;
    while (true) {
        const token = tokens.peek();
        if (token.kind == .end) return;
        if (depth == 0 and (token.is(",") or token.is(")") or token.is("=") or token.is("@"))) return;
        if (token.is("<") or token.is("(")) depth += 1;
        if ((token.is(">") or token.is(")")) and depth != 0) depth -= 1;
        _ = tokens.next();
        if (longName(token.text)) |long| {
            try writer.print("{s}<{s}>", .{ long.of, long.each });
        } else try writer.writeAll(token.text);
    }
}

const LongName = struct { of: []const u8, each: []const u8 };

/// `vec3f` in full, `mat4x4h` too. Null for any other word.
fn longName(word: []const u8) ?LongName {
    const is_vector = word.len == "vec3f".len and std.mem.startsWith(u8, word, "vec") and std.ascii.isDigit(word[3]);
    const is_matrix = word.len == "mat4x4f".len and std.mem.startsWith(u8, word, "mat") and std.ascii.isDigit(word[3]) and word[4] == 'x' and std.ascii.isDigit(word[5]);
    if (!is_vector and !is_matrix) return null;
    const each: []const u8 = switch (word[word.len - 1]) {
        'f' => "f32",
        'h' => "f16",
        'i' => "i32",
        'u' => "u32",
        else => return null,
    };
    return .{ .of = word[0 .. word.len - 1], .each = each };
}

fn isOneOf(names: []const []const u8, name: []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

test {
    _ = @import("shader_names_tests.zig");
}
