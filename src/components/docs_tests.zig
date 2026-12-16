//! **The documentation is a test.** Every component carries a description and
//! every field a tooltip, and the generated table in `docs/PROJECT_FORMAT.md`
//! is the one in this binary — both checked here, so neither can rot quietly.
const std = @import("std");
const docs = @import("docs.zig");
const components = @import("mod.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The doc itself, embedded: the test needs no working directory and no file
/// system, so it runs the same in CI, in a worktree and from an editor.
const project_format = @embedFile("project_format_doc");

test "every built-in component and every field carries a description" {
    var missing: usize = 0;
    for (components.builtin_metas) |meta| {
        if (meta.description.len == 0) {
            std.debug.print("component {s} has no description\n", .{meta.name});
            missing += 1;
        }
        for (meta.fields) |field| {
            if (field.tooltip.len != 0) continue;
            std.debug.print("{s}.{s} has no description\n", .{ meta.name, field.name });
            missing += 1;
        }
        for (meta.rows) |table| {
            if (table.tooltip.len == 0) {
                std.debug.print("{s}.{s} (rows) has no description\n", .{ meta.name, table.name });
                missing += 1;
            }
            for (table.fields) |field| {
                if (field.tooltip.len != 0) continue;
                std.debug.print("{s}.{s}[].{s} has no description\n", .{ meta.name, table.name, field.name });
                missing += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "the table in docs/PROJECT_FORMAT.md is the one this binary generates" {
    const table = try docs.componentTable(allocator, &components.builtin_metas);
    defer allocator.free(table);

    const block = docs.generatedBlock(project_format) orelse {
        std.debug.print("docs/PROJECT_FORMAT.md has no generated block ({s} … {s})\n", .{ docs.begin_marker, docs.end_marker });
        return error.NoGeneratedBlock;
    };
    if (!std.mem.eql(u8, block, table)) {
        std.debug.print(
            \\docs/PROJECT_FORMAT.md is out of date: run
            \\    zig-out/bin/zigame docs components --out docs/PROJECT_FORMAT.md
            \\
        , .{});
        // Name the first line that differs rather than printing both tables.
        var doc_lines = std.mem.splitScalar(u8, block, '\n');
        var new_lines = std.mem.splitScalar(u8, table, '\n');
        while (true) {
            const left = doc_lines.next();
            const right = new_lines.next();
            if (left == null and right == null) break;
            if (left != null and right != null and std.mem.eql(u8, left.?, right.?)) continue;
            std.debug.print("doc: {s}\nnew: {s}\n", .{ left orelse "(end)", right orelse "(end)" });
            break;
        }
        return error.ComponentTableOutOfDate;
    }
}

test "the table names every component, its defaults and its ranges" {
    const table = try docs.componentTable(allocator, &components.builtin_metas);
    defer allocator.free(table);
    for (components.builtin_metas) |meta| {
        var needle: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&needle, "| `{s}` |", .{meta.name});
        try expect(std.mem.indexOf(u8, table, name) != null);
    }
    try expect(std.mem.indexOf(u8, table, "`degrees_per_second` number 90 (-3600…3600)") != null);
    try expect(std.mem.indexOf(u8, table, "`collector_tag` string \"player\"") != null);
    try expect(std.mem.indexOf(u8, table, "`reactions` up to 4 Reaction rows") != null);
}

test "replacing the block keeps everything around it" {
    const text = "before\n" ++ docs.begin_marker ++ "\nold\n" ++ docs.end_marker ++ "\nafter\n";
    const replaced = (try docs.replaceBlock(allocator, text, "new\n")).?;
    defer allocator.free(replaced);
    try expectEqualStrings("before\n" ++ docs.begin_marker ++ "\nnew\n" ++ docs.end_marker ++ "\nafter\n", replaced);
    try expect(try docs.replaceBlock(allocator, "no markers here", "x") == null);
}
