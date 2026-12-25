//! **The effect file documents itself** (docs/EFFECTS.md -> "Every field"):
//! the tables of blocks and fields, built-in pictures and ready effects,
//! written from the declarations the parser reads. `zigame docs effects`
//! prints them, and a test holds the doc to them.
const std = @import("std");
const definition_mod = @import("definition.zig");
const curve = @import("curve.zig");
const format = @import("format.zig");
const sprites = @import("sprites.zig");
const ready = @import("ready.zig");
const sounds = @import("made_sounds.zig");

const Writer = std.Io.Writer;

/// The line that opens the generated block in a Markdown file.
pub const begin_marker = "<!-- generated: effects (zigame docs effects) -->";
/// The line that closes it.
pub const end_marker = "<!-- /generated -->";

/// One kind of block: what it is called in the file and what it is for.
const Block = struct {
    T: type,
    title: []const u8,
    text: []const u8,
};

const blocks = [_]Block{
    .{ .T = definition_mod.Definition, .title = "The file", .text = "The whole effect. Every list below holds at most 16 parts (8 settings), and every part has a name of its own." },
    .{ .T = definition_mod.Emitter, .title = "`emitters`", .text = "Many small things that are born, move and go." },
    .{ .T = definition_mod.Shape, .title = "`shape` of an emitter", .text = "Where its particles appear." },
    .{ .T = definition_mod.Force, .title = "`forces` of an emitter", .text = "What pushes its particles about: at most six." },
    .{ .T = definition_mod.ParentEvent, .title = "`parent` of an emitter", .text = "Its particles come from another emitter's particles." },
    .{ .T = definition_mod.Plays, .title = "`plays` of an emitter", .text = "Another effect that begins where one of its particles lands, dies or appears." },
    .{ .T = definition_mod.Sheet, .title = "`sheet` of an emitter", .text = "How a picture of many frames is cut and played." },
    .{ .T = definition_mod.BySpeed, .title = "`by_speed` of an emitter", .text = "What a particle looks like by how fast it is, on top of what it looks like by its age." },
    .{ .T = definition_mod.ParticleLight, .title = "`light` of an emitter", .text = "Small lights some of its particles carry." },
    .{ .T = definition_mod.Beam, .title = "`beams`", .text = "A line of light between two places: a ray, a laser, lightning, a rope." },
    .{ .T = definition_mod.Ribbon, .title = "`ribbons`", .text = "The band a blade, a wing or a wheel leaves behind it." },
    .{ .T = definition_mod.Fluid, .title = "`fluids`", .text = "Smoke and fire that flow: a small box of air, moved cell by cell on the graphics card. At most four are live at once; past that, far away and in a browser the emitter named by `instead` is drawn." },
    .{ .T = definition_mod.Pour, .title = "`pours` of a fluid", .text = "Where smoke, heat and fuel come into the box: at most four." },
    .{ .T = definition_mod.Light, .title = "`lights`", .text = "A light the effect throws on the world." },
    .{ .T = definition_mod.Decal, .title = "`decals`", .text = "A mark on the ground or the wall, or a circle of light." },
    .{ .T = definition_mod.Sound, .title = "`sounds`", .text = "A sound at a moment of the effect." },
    .{ .T = definition_mod.Shake, .title = "`shakes`", .text = "The camera shakes, less the further away it is." },
    .{ .T = definition_mod.Screen, .title = "`screens`", .text = "The whole picture answers: a flash, dark edges, a blur, a tint." },
    .{ .T = definition_mod.Setting, .title = "`settings`", .text = "A number or a colour the game sets by name." },
};

/// Every table, in the order the doc has them.
pub fn write(writer: *Writer) Writer.Error!void {
    inline for (blocks) |block| {
        try writer.print("\n### {s}\n\n{s}\n\n| Field | Takes | Default | What it does |\n| --- | --- | --- | --- |\n", .{ block.title, block.text });
        const plain: block.T = .{};
        inline for (@typeInfo(block.T).@"struct".field_names) |name| {
            const T = @FieldType(block.T, name);
            const info: definition_mod.Info = @field(block.T.info, name);
            try writer.print("| `{s}` | ", .{name});
            try writeKind(T, writer, info);
            try writer.writeAll(" | ");
            try writeDefault(T, writer, &@field(plain, name));
            try writer.print(" | {s} |\n", .{info.help});
        }
    }
    try writer.writeAll("\n### Built-in pictures\n\n| Name | What it is | For |\n| --- | --- | --- |\n");
    for (&sprites.all) |*sprite| {
        try writer.print("| `{s}` | {s} | {s} |\n", .{ sprite.name, sprite.about, switch (sprite.use) {
            .particle => "emitters",
            .strip => "beams, ribbons",
            .mark => "decals",
        } });
    }
    try writer.writeAll("\n### Sounds the engine makes\n\n`made:` and one of these; the first five go on without a seam, for `\"loop\": true`: ");
    for (sounds.names(), 0..) |name, index| try writer.print("{s}`{s}`", .{ if (index > 0) ", " else "", name });
    try writer.writeAll(".\n");
}

/// The tables of the ready effects, from what each says about itself.
pub fn writeReady(gpa: std.mem.Allocator, writer: *Writer) (Writer.Error || format.Error)!void {
    try writer.writeAll("\n### The ready set\n\n| Name | What it looks like | Settings besides `size`, `speed`, `target`, `seed` |\n| --- | --- | --- |\n");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (&ready.all) |*file| {
        _ = arena.reset(.retain_capacity);
        var diag: format.Diag = .{};
        const definition = try format.parse(arena.allocator(), file.text, &diag);
        try writer.print("| `{s}` | {s} | ", .{ file.name, definition.about.slice() });
        for (definition.settings, 0..) |*setting, index| try writer.print("{s}`{s}`", .{ if (index > 0) ", " else "", setting.name.slice() });
        try writer.writeAll(" |\n");
    }
}

/// The whole generated block. Caller frees.
pub fn blockText(gpa: std.mem.Allocator) (error{OutOfMemory} || format.Error)![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer) catch return error.OutOfMemory;
    writeReady(gpa, &out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.toOwnedSlice();
}

/// What a field takes, in the doc's words.
fn writeKind(comptime T: type, writer: *Writer, info: definition_mod.Info) Writer.Error!void {
    switch (T) {
        f32, u32 => {
            try writer.writeAll(if (T == u32) "whole number" else "number");
            try writeLimits(writer, info);
        },
        bool => try writer.writeAll("true or false"),
        curve.Range => {
            try writer.writeAll("range");
            try writeLimits(writer, info);
        },
        curve.Curve => try writer.writeAll("curve"),
        curve.Gradient => try writer.writeAll("colours"),
        curve.Color => try writer.writeAll("colour"),
        [3]f32 => try writer.writeAll("`[x, y, z]`"),
        else => switch (@typeInfo(T)) {
            .optional => |optional| try writeKind(optional.child, writer, info),
            .@"enum" => |enumeration| {
                inline for (enumeration.field_names, 0..) |name, index| try writer.print("{s}`{s}`", .{ if (index > 0) ", " else "", name });
            },
            .pointer => try writer.writeAll("list"),
            .@"struct" => try writer.writeAll(if (@hasDecl(T, "max_len")) "text" else "block"),
            else => comptime unreachable,
        },
    }
}

fn writeLimits(writer: *Writer, info: definition_mod.Info) Writer.Error!void {
    if (info.least <= -1e6 and info.most >= 1e6) return;
    try writer.print(", {d} to {d}", .{ info.least, info.most });
}

fn writeDefault(comptime T: type, writer: *Writer, value: *const T) Writer.Error!void {
    switch (@typeInfo(T)) {
        .optional => return writer.writeAll("none"),
        .pointer => return writer.writeAll("`[]`"),
        .@"struct" => if (@hasDecl(T, "info")) return writer.writeAll("its own"),
        else => {},
    }
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "max_len") and value.len == 0) return writer.writeAll("empty");
    try writer.writeByte('`');
    try format.writeAny(T, writer, value);
    try writer.writeByte('`');
}

/// The generated block inside `text`, or null when the markers are missing.
pub fn generatedBlock(text: []const u8) ?[]const u8 {
    const marker = std.mem.find(u8, text, begin_marker) orelse return null;
    const start = marker + begin_marker.len + 1;
    if (start > text.len) return null;
    const end = std.mem.findPos(u8, text, start, end_marker) orelse return null;
    return text[start..end];
}

/// `text` with its generated block replaced. Caller frees; null without one.
pub fn replaceBlock(gpa: std.mem.Allocator, text: []const u8, block: []const u8) error{OutOfMemory}!?[]u8 {
    const old = generatedBlock(text) orelse return null;
    const start = @intFromPtr(old.ptr) - @intFromPtr(text.ptr);
    return try std.mem.concat(gpa, u8, &.{ text[0..start], block, text[start + old.len ..] });
}

test {
    _ = @import("reference_tests.zig");
}
