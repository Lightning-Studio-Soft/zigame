//! `tools/graph plan`: CI's shards of the core tier, on a small tree.
//!
//!   leaf.zig <- mid.zig <- mid_tests.zig      other.zig <- other_tests.zig
//!      ^- leaf_tests.zig, lazy_host.zig <- lazy_tests.zig, fuzz/targets/leaf_fuzz.zig
//!
//! `lazy_host.zig`'s `test {}` block names `lazy_tests.zig`, and core.zig names
//! `lazy_host.zig` from its own test block only in the `named` tree: in the
//! other, a filter finds none of its tests.
const std = @import("std");
const cli = @import("cli.zig");
const test_tree = @import("test_tree.zig");
const Tree = test_tree.Tree;
const expectHas = test_tree.expectHas;
const expectLacks = test_tree.expectLacks;

const gpa = std.testing.allocator;
const io = std.testing.io;

fn core(comptime names_lazy_host: bool, comptime more: []const u8) []const u8 {
    const head =
        \\pub const leaf = @import("leaf.zig");
        \\pub const mid = @import("mid.zig");
        \\pub const other = @import("other.zig");
        \\pub const lazy_host = @import("lazy_host.zig");
        \\
        \\test {
        \\    _ = @import("leaf_tests.zig");
        \\    _ = @import("mid_tests.zig");
        \\    _ = @import("other_tests.zig");
        \\    _ = @import("net/wire_tests.zig");
        \\    _ = @import("web/wire_tests.zig");
        \\    _ = @import("fuzz/targets/leaf_fuzz.zig");
        \\    _ = @import("fuzz/targets/other_fuzz.zig");
        \\
    ;
    return head ++ (if (names_lazy_host) "    _ = @import(\"lazy_host.zig\");\n" else "") ++ more ++ "}\n";
}

fn tree(comptime names_lazy_host: bool, comptime more: []const u8) [16]test_tree.File {
    return .{
        .{ "build.zig", "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.path(\"src/core.zig\");\n}\n" },
        .{ ".zigversion", "0.1\n" },
        .{ "src/core.zig", core(names_lazy_host, more) },
        .{ "src/leaf.zig", "pub fn one() u8 {\n    return 1;\n}\n" },
        .{ "src/mid.zig", "const leaf = @import(\"leaf.zig\");\npub fn two() u8 {\n    return leaf.one() + 1;\n}\n" },
        .{ "src/other.zig", "pub fn alone() u8 {\n    return 7;\n}\n" },
        .{ "src/orphan.zig", "pub fn unused() u8 {\n    return 0;\n}\n" },
        .{ "src/lazy_host.zig", "const leaf = @import(\"leaf.zig\");\npub fn three() u8 {\n    return leaf.one() + 2;\n}\n\ntest {\n    _ = @import(\"lazy_tests.zig\");\n}\n" },
        .{ "src/leaf_tests.zig", "const leaf = @import(\"leaf.zig\");\ntest \"leaf answers one\" {\n    _ = leaf.one();\n}\ntest \"leaf answers one again\" {\n    _ = leaf.one();\n}\n" },
        .{ "src/mid_tests.zig", "const mid = @import(\"mid.zig\");\ntest \"mid answers two\" {\n    _ = mid.two();\n}\n" },
        .{ "src/other_tests.zig", "const other = @import(\"other.zig\");\ntest \"other stands alone\" {\n    _ = other.alone();\n}\n" },
        .{ "src/lazy_tests.zig", "const lazy_host = @import(\"lazy_host.zig\");\ntest \"lazy host answers three\" {\n    _ = lazy_host.three();\n}\n" },
        .{ "src/net/wire_tests.zig", "test \"the net wire holds\" {}\n" },
        .{ "src/web/wire_tests.zig", "test \"the web wire holds\" {}\n" },
        .{ "src/fuzz/targets/leaf_fuzz.zig", "const leaf = @import(\"../../leaf.zig\");\npub const target = .{ .name = \"leaf\" };\n" },
        .{ "src/fuzz/targets/other_fuzz.zig", "const other = @import(\"../../other.zig\");\npub const target = .{ .name = \"other\" };\n" },
    };
}

const Answer = struct {
    code: u8,
    text: []u8,

    fn deinit(answer: Answer) void {
        gpa.free(answer.text);
    }
};

fn plan(comptime names_lazy_host: bool, args: []const []const u8) !Answer {
    return planIn(&tree(names_lazy_host, ""), args);
}

/// The plan on the tree with `extra` files added, each `_tests.zig` among them named
/// from core.zig's test block: their tests count in its totals.
fn planWith(comptime extra: []const test_tree.File, args: []const []const u8) !Answer {
    return planIn(&(tree(true, comptime testImports(extra)) ++ extra[0..extra.len].*), args);
}

fn testImports(comptime extra: []const test_tree.File) []const u8 {
    var lines: []const u8 = "";
    for (extra) |file| {
        if (std.mem.endsWith(u8, file[0], "_tests.zig")) lines = lines ++ "    _ = @import(\"" ++ file[0]["src/".len..] ++ "\");\n";
    }
    return lines;
}

fn planIn(files: []const test_tree.File, args: []const []const u8) !Answer {
    var t = try Tree.init(files);
    defer t.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const full = try std.mem.concat(gpa, []const u8, &.{ &.{"plan"}, args });
    defer gpa.free(full);
    const code = try cli.run(gpa, io, t.places(), full, &out.writer);
    return .{ .code = code, .text = try out.toOwnedSlice() };
}

test "graph plan: with no file, every test file of the core tier, split by test count" {
    const answer = try plan(true, &.{ "--shards", "2" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: everything (no changed file was given): 6 test files, 7 named tests in core `test`");
    try expectHas(answer.text, "shard 1: ");
    try expectHas(answer.text, "shard 2: ");
    try expectHas(answer.text, "-Dtest-filter=leaf_tests");
    try expectHas(answer.text, "-Dtest-filter=other_tests");
    try expectHas(answer.text, "-Dtest-filter=lazy_tests");
    try expectHas(answer.text, "fuzz: 2 of 2 targets");
}

test "graph plan: a change selects the test files that import it at any depth, and only those" {
    const answer = try plan(true, &.{ "--shards", "4", "src/leaf.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file reach 3 of 6 test files, 4 of 7 named tests");
    try expectHas(answer.text, "-Dtest-filter=leaf_tests");
    try expectHas(answer.text, "-Dtest-filter=mid_tests");
    try expectHas(answer.text, "-Dtest-filter=lazy_tests");
    try expectLacks(answer.text, "other_tests");
    try expectLacks(answer.text, "wire_tests");
    try expectHas(answer.text, "fuzz: 1 of 2 targets leaf_fuzz.zig");
}

test "graph plan: shards hold at least --shard-tests tests each, and none is planned when no test file is reached" {
    const few = try plan(true, &.{ "--shards", "4", "--shard-tests", "3", "src/leaf.zig" });
    defer few.deinit();
    try expectHas(few.text, "shard 2: ");
    try expectLacks(few.text, "shard 3: ");

    const none = try plan(true, &.{ "--shards", "4", "src/orphan.zig" });
    defer none.deinit();
    try std.testing.expectEqual(@as(u8, 0), none.code);
    try expectHas(none.text, "reach 0 of 6 test files");
    try expectLacks(none.text, "shard 1");
    try expectHas(none.text, "fuzz: 0 of 2 targets");
}

test "graph plan: a test file reached only through a declaration no test block names stops the plan, by name" {
    // A filtered build analyses no such declaration, so no shard would run
    // lazy_tests.zig's tests: the plan refuses rather than leave them out.
    const refused = try plan(false, &.{ "--shards", "2", "src/lazy_host.zig" });
    defer refused.deinit();
    try std.testing.expectEqual(@as(u8, 1), refused.code);
    try expectHas(refused.text, "plan: 1 test file a filtered build cannot find, so no shard would run it:");
    try expectHas(refused.text, "src/lazy_tests.zig: src/core.zig → src/lazy_host.zig → src/lazy_tests.zig");
    try expectHas(refused.text, "A test file a filter cannot find");

    // Named from the root's test block, a change to it runs its tests.
    const named = try plan(true, &.{ "--shards", "2", "src/lazy_host.zig" });
    defer named.deinit();
    try std.testing.expectEqual(@as(u8, 0), named.code);
    try expectHas(named.text, "-Dtest-filter=lazy_tests");
    try expectLacks(named.text, "cannot find");
}

test "graph plan: a path it cannot follow, or a file that is gone, plans everything" {
    const build = try plan(true, &.{ "src/leaf.zig", "build.zig" });
    defer build.deinit();
    try expectHas(build.text, "plan: everything (build.zig is not Zig source under src/ that the graph follows): 6 test files");

    const gone = try plan(true, &.{"src/gone.zig"});
    defer gone.deinit();
    try expectHas(gone.text, "plan: everything (src/gone.zig is not Zig source under src/ that the graph follows)");
}

test "graph plan: two test files with one name are told apart by their folders" {
    const answer = try plan(true, &.{ "--shards", "1" });
    defer answer.deinit();
    try expectHas(answer.text, "-Dtest-filter=net.wire_tests.test");
    try expectHas(answer.text, "-Dtest-filter=web.wire_tests.test");
}

test "graph plan: --json gives each shard's filter words and the fuzz targets' files" {
    const answer = try plan(true, &.{ "--json", "--shards", "2", "src/other.zig" });
    defer answer.deinit();
    try expectHas(answer.text, "\"everything\":false");
    try expectHas(answer.text, "\"selected_files\":1");
    try expectHas(answer.text, "\"shards\":[{\"tests\":1,\"files\":1,\"filters\":[\"other_tests\"]}]");
    try expectHas(answer.text, "\"fuzz_targets\":[\"src/fuzz/targets/other_fuzz.zig\"]");
    try expectHas(answer.text, "\"unfindable\":[]");
}

test "graph plan: a test that reads the source tree at run time runs for every change, imported or not" {
    // It imports nothing the change touches, but it reads every file under src/
    // when it runs, so a change it can see is one the plan must run it for.
    const scan = .{ "src/scan_tests.zig", "const std = @import(\"std\");\ntest \"no file under src calls exit\" {\n    _ = try std.Io.Dir.cwd().openDir(std.testing.io, \"src\", .{ .iterate = true });\n}\n" };
    const answer = try planWith(&.{scan}, &.{ "--shards", "4", "src/orphan.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file reach 1 of 7 test files, 1 of 8 named tests");
    try expectHas(answer.text, "-Dtest-filter=scan_tests");
}

test "graph plan: a file that is not Zig is followed through the Zig files that embed it" {
    const shader = .{ "src/shaders/glow.wgsl", "fn main() {}\n" };
    const embeds = .{ "src/glow.zig", "pub const source = @embedFile(\"shaders/glow.wgsl\");\n" };
    const glow_tests = .{ "src/glow_tests.zig", "const glow = @import(\"glow.zig\");\ntest \"the glow shader has a main\" {\n    _ = glow.source;\n}\n" };
    const answer = try planWith(&.{ shader, embeds, glow_tests }, &.{ "--shards", "4", "src/shaders/glow.wgsl" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file reach 1 of 7 test files, 1 of 8 named tests");
    try expectHas(answer.text, "-Dtest-filter=glow_tests");

    // One nothing embeds (a C source build.zig compiles, a note) still plans everything.
    const loose = try planWith(&.{ shader, embeds, glow_tests }, &.{"src/native/guard.c"});
    defer loose.deinit();
    try expectHas(loose.text, "plan: everything (src/native/guard.c is not Zig source under src/ that the graph follows, nor a file one embeds)");
}
