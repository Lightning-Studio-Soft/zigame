//! Fuzz target: `assets/shaders/*.wgsl` — what `project/shader_check.zig` says
//! of a project's shader, and the module such a file is compiled as
//! (`gpu/custom_module.zig`). The engine's part is a small one made up
//! (`custom_module_tests.engine`), so that the variants' names meet it. Nothing
//! of that module but a name is changed, no line moves, and only a byte order
//! mark ahead of the file is left out; and it declares no name twice that the
//! file declares once.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const custom_module = @import("../../gpu/custom_module.zig");
const custom_module_tests = @import("../../gpu/custom_module_tests.zig");
const wgsl = @import("../../gpu/wgsl.zig");
const shader_check = @import("../../project/shader_check.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `assets/shaders/*.wgsl`, a custom material's shader.
pub const target = Target{
    .name = "shader",
    .format = .text,
    .run = runShader,
    .dictionary = &.{
        "fn surface(in: Surface) -> vec4<f32> {", "air_density", "Haze",         "step",   "LIT_HAZE",  "fs_custom", "surface", "zg1_",
        "const ",                                 "fn ",         "struct ",      "alias ", "override ", "var<",      "var ",    "PI",
        "@builtin(",                              "@size(",      "@",            ".",      "->",        ": f32",     " = ",     "1.0",
        "/*",                                     "*/",          "//",           "\n",     "(",         ")",         "{",       "}",
        "<",                                      ">",           ";",            ",",      "\xc3\xa9",  "\r\n",      "env.",    "case ",
        "fn mirror(s: Surface) -> Mirror {",      "Mirror",      "\xef\xbb\xbf",
    },
};

fn runShader(allocator: Allocator, input: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const engine = custom_module_tests.engine;
    const file = wgsl.withoutByteOrderMark(input);
    _ = shader_check.hasMirror(file);

    const module = try custom_module.composeWith(allocator, engine, input);
    defer allocator.free(module);
    var rest: []const u8 = module;
    for ([_][]const u8{ engine.before, try std.mem.concat(arena, u8, &.{ file, "\n" }), engine.after }) |part| {
        const lines = linesOf(rest, std.mem.count(u8, part, "\n"));
        if (!isSameButForNames(part, lines)) return common.oracle("shader: more than a name was changed", part, lines);
        rest = rest[lines.len..];
    }
    if (rest.len != 0) return common.oracle("shader: the module goes on past its last part", "", rest);
    if (try timesRepeated(arena, module) > try timesRepeated(arena, file)) return common.oracle("shader: a name of the file's is the engine's too", input, module);

    if (shader_check.checkScreen(input)) |finding| {
        if (finding.line > wgsl.lineAt(input, input.len)) return common.oracle("screen shader: a breach is past the last line", input, finding.message);
    }
    const finding = shader_check.check(input) orelse return;
    if (finding.line > wgsl.lineAt(input, input.len)) return common.oracle("shader: a breach is said to be past the file's last line", input, finding.message);
    return error.Refused;
}

/// The first `count` lines of `text`, or all of one that has fewer.
fn linesOf(text: []const u8, count: usize) []const u8 {
    var at: usize = 0;
    for (0..count) |_| at = 1 + (std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return text);
    return text[0..at];
}

/// Whether `is` is `was`, comments and blanks too, but for what some of its
/// words have ahead of them now.
fn isSameButForNames(was: []const u8, is: []const u8) bool {
    var old: wgsl.Tokens = .{ .text = was };
    var new: wgsl.Tokens = .{ .text = is };
    while (true) {
        const old_blank = old.at;
        const new_blank = new.at;
        const word = old.next();
        const renamed = new.next();
        if (!std.mem.eql(u8, was[old_blank..word.at], is[new_blank..renamed.at])) return false;
        if (renamed.kind != word.kind or !std.mem.endsWith(u8, renamed.text, word.text)) return false;
        if (word.kind != .word and renamed.text.len != word.text.len) return false;
        if (word.kind == .end) return true;
    }
}

/// How many declarations in `text` are of a name that it has declared before.
fn timesRepeated(arena: Allocator, text: []const u8) error{OutOfMemory}!usize {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = text } };
    var count: usize = 0;
    while (declared.next()) |each| {
        if ((try names.getOrPut(arena, each.name)).found_existing) count += 1;
    }
    return count;
}
