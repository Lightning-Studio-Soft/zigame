//! The doc of the effect file is the one the parser's own declarations give.
const std = @import("std");
const reference = @import("reference.zig");
const definition_mod = @import("definition.zig");
const ready = @import("ready.zig");
const docs_bundle = @import("docs_bundle");

const testing = std.testing;
const allocator = testing.allocator;

/// The doc itself, as the executable carries it.
const doc = for (docs_bundle.files) |file| {
    if (std.mem.eql(u8, file.path, "docs/EFFECTS.md")) break file.bytes;
} else @compileError("the engine has no docs/EFFECTS.md");

test "effects: the tables in docs/EFFECTS.md are the ones the parser's declarations give" {
    const block = try reference.blockText(allocator);
    defer allocator.free(block);
    const written = reference.generatedBlock(doc) orelse {
        std.debug.print("docs/EFFECTS.md has no generated block ({s} ... {s})\n", .{ reference.begin_marker, reference.end_marker });
        return error.NoGeneratedBlock;
    };
    if (std.mem.eql(u8, written, block)) return;
    std.debug.print(
        \\docs/EFFECTS.md is out of date: run
        \\    zig-out/bin/zigame docs effects --out docs/EFFECTS.md
        \\
    , .{});
    var doc_lines = std.mem.splitScalar(u8, written, '\n');
    var new_lines = std.mem.splitScalar(u8, block, '\n');
    while (true) {
        const left = doc_lines.next();
        const right = new_lines.next();
        if (left == null and right == null) break;
        if (left != null and right != null and std.mem.eql(u8, left.?, right.?)) continue;
        std.debug.print("doc: {s}\nnew: {s}\n", .{ left orelse "(end)", right orelse "(end)" });
        break;
    }
    return error.EffectTablesOutOfDate;
}

test "effects: every field of the file says what it does, in one line a table can hold" {
    const block = try reference.blockText(allocator);
    defer allocator.free(block);
    inline for (.{ definition_mod.Definition, definition_mod.Emitter, definition_mod.Force, definition_mod.Beam, definition_mod.Ribbon, definition_mod.Light, definition_mod.Decal, definition_mod.Sound, definition_mod.Shake, definition_mod.Screen, definition_mod.Setting, definition_mod.Shape, definition_mod.Sheet }) |T| {
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            const help = @field(T.info, name).help;
            try testing.expect(help.len > 8);
            try testing.expect(std.mem.findAny(u8, help, "|\n") == null);
        }
    }
    for (&ready.all) |*file| {
        var buffer: [80]u8 = undefined;
        try testing.expect(std.mem.find(u8, block, try std.fmt.bufPrint(&buffer, "| `{s}` |", .{file.name})) != null);
    }
}

test "effects: the block of the doc is put in place of the old one, and nothing else moves" {
    const text = "before\n" ++ reference.begin_marker ++ "\nold\n" ++ reference.end_marker ++ "\nafter";
    const written = (try reference.replaceBlock(allocator, text, "new\n")).?;
    defer allocator.free(written);
    try testing.expectEqualStrings("before\n" ++ reference.begin_marker ++ "\nnew\n" ++ reference.end_marker ++ "\nafter", written);
    try testing.expectEqual(null, try reference.replaceBlock(allocator, "no block here", "new\n"));
}
