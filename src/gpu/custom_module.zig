//! **The module a custom material is compiled as** (docs/RENDERING.md ->
//! "Custom materials"): the engine's shaders, the project's file after them,
//! and the entry points that call its `surface` and optional `mirror`.
//!
//! **What a file may call its own never shrinks.** WGSL has one namespace, so a
//! function we add to `pbr.wgsl` would collide with a project's own of that
//! name, in a file that compiled until then. So the two never meet: `compose`
//! calls one of them something else, in the text of that one module. Nobody who
//! adds to the engine's shaders has to think of it, and `tell` puts what a compiler
//! says of the module back into the lines and the names of the file.
//!
//! Only what the first release of this major version had is refused, as it was
//! then: `project/shader_check.zig` says so with the line, before any compiler
//! sees the file. What a file may call is held to each release by
//! `surface/shader_names.zig`.
const std = @import("std");
const shader_check = @import("../project/shader_check.zig");
const software_surface = @import("software_surface.zig");
const sun_asks = @import("sun_asks.zig");
const wgsl = @import("wgsl.zig");

const Allocator = std.mem.Allocator;

/// The engine's part ahead of the file, for a mesh that is not skinned.
pub const custom_prefix = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++ @embedFile("../shaders/custom_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ "\n";
/// The same for a skinned one.
pub const custom_skin_prefix = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/vertex_io_skin.wgsl") ++ @embedFile("../shaders/standard_skin_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ "\n";
/// What comes after the file, where that asks for no other place than it draws.
pub const custom_suffix = @embedFile("../shaders/custom_material.wgsl") ++ sun_asks.sides;
/// And where it may (`sun_asks.mayAskElsewhere`).
pub const custom_asking_suffix = @embedFile("../shaders/custom_material.wgsl") ++ sun_asks.elsewhere;
/// The public result type and the fragment entry that consumes it.
pub const mirror_source = @embedFile("../shaders/custom_mirror.wgsl");
const mirror_suffix = @embedFile("../shaders/reflection_output.wgsl") ++ mirror_source;

/// The same two for a hard sun alone (`sun_asks.Suns`).
const custom_hard_suffix = @embedFile("../shaders/custom_material.wgsl") ++ sun_asks.sides_hard;
const custom_asking_hard_suffix = @embedFile("../shaders/custom_material.wgsl") ++ sun_asks.elsewhere_hard;

/// The engine's part of a module, on both sides of the file.
pub const Engine = struct {
    before: []const u8,
    after: []const u8,
    entry: []const u8 = shader_check.entry_point,
    mirrors: bool = false,
    /// Another function the engine's part calls where the file has it.
    second_entry: []const u8 = "",

    pub fn of(skinned: bool) Engine {
        return .{ .before = if (skinned) custom_skin_prefix else custom_prefix, .after = custom_suffix };
    }

    /// Keep the prefix fixed so a compiler's line still maps to the file.
    pub fn material(file: []const u8, skinned: bool, suns: sun_asks.Suns) Engine {
        var engine: Engine = .of(skinned);
        engine.mirrors = shader_check.hasMirror(file);
        const ends: [2][]const u8 = switch (suns) {
            .both => if (sun_asks.mayAskElsewhere(file)) .{ custom_asking_suffix, custom_asking_suffix ++ mirror_suffix } else .{ custom_suffix, custom_suffix ++ mirror_suffix },
            .hard => if (sun_asks.mayAskElsewhere(file)) .{ custom_asking_hard_suffix, custom_asking_hard_suffix ++ mirror_suffix } else .{ custom_hard_suffix, custom_hard_suffix ++ mirror_suffix },
        };
        engine.after = ends[@intFromBool(engine.mirrors)];
        return engine;
    }
};

/// The text the compiler gets for a project's `file`, for such `suns`. Caller frees.
pub fn compose(allocator: Allocator, file: []const u8, skinned: bool, suns: sun_asks.Suns) error{OutOfMemory}![]u8 {
    return composeWith(allocator, .material(file, skinned, suns), file);
}

pub fn composeWith(allocator: Allocator, given: Engine, file: []const u8) error{OutOfMemory}![]u8 {
    const source = wgsl.withoutByteOrderMark(file);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Before any name is changed: the way to that driver's shader goes by whole lines of ours.
    var engine = given;
    if (software_surface.ofDriver(arena, given.before)) |before| engine.before = before;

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
    _ = names.swapRemove(engine.entry);
    if (engine.mirrors) _ = names.swapRemove("mirror");
    _ = names.swapRemove(engine.second_entry);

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

/// What a compiler said of a project's file, for the person who wrote the file.
pub const Told = struct {
    /// The line of the file, or null when the message is about another place.
    line: ?usize,
    /// One line: what is wrong and, where the compiler gives it, why.
    words: []const u8,
};

/// A compiler's `message` about the module of a project's `file`, in the lines
/// and the names of that file. The compiler sees the engine's part too, and
/// some of the names as `compose` changed them. The words are `arena`'s.
pub fn tell(arena: Allocator, file: []const u8, skinned: bool, message: []const u8) error{OutOfMemory}!Told {
    return tellWith(arena, file, .material(file, skinned, .both), message);
}

/// Translate an error from either kind of project shader.
pub fn tellWith(arena: Allocator, file: []const u8, engine: Engine, message: []const u8) error{OutOfMemory}!Told {
    const source = wgsl.withoutByteOrderMark(file);
    var line = lineIn(message, engine.before);
    if (line) |found| {
        // `surface` with another result than the engine's part expects.
        if (found > wgsl.lineAt(source, source.len)) line = null;
    }
    const ahead = try unusedPrefix(arena, &.{ engine.before, source, engine.after });
    const words = try std.mem.replaceOwned(u8, arena, try whatIsWrong(arena, message), ahead, "");
    return .{ .line = line, .words = words[0..toldBytes(words)] };
}

/// The most of `words` that is told: a page's log takes a line of 2 KB (`web/host.zig`)
/// and drops a longer one, with the file's name in it.
const most_words_bytes = 600;

/// How many bytes of `words` are told, never half a character.
fn toldBytes(words: []const u8) usize {
    if (words.len <= most_words_bytes) return words.len;
    var end: usize = most_words_bytes;
    while (end > 0 and words[end] & 0xC0 == 0x80) end -= 1;
    return end;
}

/// The one line of `message` that says what is wrong. A message that has none is given on
/// one line: from its first error on where the graphics driver's own compiler wrote it
/// (`(1400,9-31): error X3511: unable to unroll loop`, all its warnings before it), else
/// from its beginning.
fn whatIsWrong(arena: Allocator, message: []const u8) error{OutOfMemory}![]const u8 {
    _, const said = std.mem.cut(u8, message, "error: ") orelse {
        const before_error = ": ";
        const from = if (std.mem.indexOf(u8, message, before_error ++ "error ")) |at| at + before_error.len else 0;
        var whole: std.ArrayList(u8) = .empty;
        var words = std.mem.tokenizeAny(u8, message[from..], " \t\r\n");
        while (words.next()) |word| {
            if (whole.items.len != 0) try whole.append(arena, ' ');
            try whole.appendSlice(arena, word);
        }
        return whole.items;
    };
    const first, const rest = std.mem.cutScalar(u8, said, '\n') orelse .{ said, "" };
    const what = std.mem.trimEnd(u8, first, " \r");
    // naga draws the place and then says why, the nearest cause last:
    // `= Requires 1 arguments, but 2 are provided`.
    var why: []const u8 = "";
    var lines = std.mem.splitScalar(u8, rest, '\n');
    while (lines.next()) |each| why = std.mem.cutPrefix(u8, std.mem.trim(u8, each, " \t\r"), "= ") orelse why;
    return if (why.len == 0) what else std.mem.concat(arena, u8, &.{ what, ": ", why });
}

/// The line IN THE PROJECT'S FILE a compiler message points at, or null: its
/// `<line>:<column>` counts in the composed module (naga writes `wgsl:1788:7`
/// or `custom_material:1788:7`, a browser `:1788:7`).
pub fn errorLine(message: []const u8, skinned: bool) ?usize {
    return lineIn(message, Engine.of(skinned).before);
}

fn lineIn(message: []const u8, prefix: []const u8) ?usize {
    const module_line = placeIn(message) orelse return null;
    const before = std.mem.count(u8, prefix, "\n");
    if (module_line <= before) return null;
    return module_line - before;
}

/// The first line with a column from the words `error: ` on: a browser says its
/// warnings before them, each with a place of its own.
fn placeIn(message: []const u8) ?usize {
    const said = std.mem.indexOf(u8, message, "error: ") orelse 0;
    var at = if (std.mem.lastIndexOfScalar(u8, message[0..said], '\n')) |end| end + 1 else 0;
    while (std.mem.indexOfAnyPos(u8, message, at, "0123456789")) |start| {
        at = start;
        while (at < message.len and std.ascii.isDigit(message[at])) at += 1;
        const has_column = at + 1 < message.len and message[at] == ':' and std.ascii.isDigit(message[at + 1]);
        if (has_column) return std.fmt.parseInt(usize, message[start..at], 10) catch null;
    }
    return null;
}

test {
    _ = @import("custom_module_tests.zig");
}
