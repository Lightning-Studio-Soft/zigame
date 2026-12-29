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

/// The small tree with an engine above the core tier. The engine's own test files, by how many
/// imports they are from leaf.zig: draw_tests and slow_tests (through draw.zig) 2, far_tests
/// (through far.zig and draw.zig) 3; apart_tests imports none of it.
const engine_tree = tree(true, "") ++ [_]test_tree.File{
    .{ "src/engine.zig", "pub const core = @import(\"core.zig\");\npub const draw = @import(\"draw.zig\");\ntest {\n    _ = @import(\"draw_tests.zig\");\n    _ = @import(\"far_tests.zig\");\n    _ = @import(\"slow_tests.zig\");\n    _ = @import(\"apart_tests.zig\");\n}\n" },
    .{ "src/draw.zig", "const leaf = @import(\"leaf.zig\");\npub fn draw() u8 {\n    return leaf.one();\n}\n" },
    .{ "src/far.zig", "const draw = @import(\"draw.zig\");\npub fn far() u8 {\n    return draw.draw();\n}\n" },
    .{ "src/draw_tests.zig", "const draw = @import(\"draw.zig\");\ntest \"it draws\" {\n    _ = draw.draw();\n}\n" },
    .{ "src/far_tests.zig", "const far = @import(\"far.zig\");\ntest \"it draws far\" {\n    _ = far.far();\n}\n" },
    .{ "src/slow_tests.zig", "const draw = @import(\"draw.zig\");\ntest \"it draws slowly\" {\n    _ = draw.draw();\n}\n" },
    .{ "src/apart_tests.zig", "test \"it stands apart\" {}\n" },
    // Nanoseconds, a tab, a file: 5 s, 3 s and 700 s.
    .{ "weights.tsv", "# what each costs\n5000000000\tdraw_tests\n3000000000\tfar_tests\n700000000000\tslow_tests\n" },
};

test "graph plan: --tier engine plans the test files only the engine's binary holds" {
    const answer = try planIn(&engine_tree, &.{ "--tier", "engine", "--shards", "1", "src/leaf.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file reach 3 of 4 test files, 3 of 4 named tests only `test:all` holds");
    try expectHas(answer.text, "-Dtest-filter=far_tests");
    try expectLacks(answer.text, "leaf_tests");
    try expectLacks(answer.text, "apart_tests");
    try expectLacks(answer.text, "fuzz:");

    const unknown = try planIn(&engine_tree, &.{ "--tier", "moon", "src/leaf.zig" });
    defer unknown.deinit();
    try std.testing.expectEqual(@as(u8, 2), unknown.code);
}

test "graph plan: --budget takes the test files nearest the change that fit, and names what it leaves" {
    // One process with 7 s: draw_tests (2 imports away, 5 s) goes first, though far_tests (3 away)
    // is cheaper; then far_tests no longer fits. slow_tests is longer than any process has.
    const tight = try planIn(&engine_tree, &.{ "--tier", "engine", "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/leaf.zig" });
    defer tight.deinit();
    try std.testing.expectEqual(@as(u8, 0), tight.code);
    try expectHas(tight.text, "shard 1: 1 files, 1 tests, 5 s: -Dtest-filter=draw_tests");
    try expectHas(tight.text, "left out: 2 test files, 2 tests: slow_tests (700 s), far_tests (3 s)");

    // A second shard is far_tests', and no third is planned: slow_tests' one test, once started,
    // would run for 700 s.
    const wider = try planIn(&engine_tree, &.{ "--tier", "engine", "--shards", "4", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/leaf.zig" });
    defer wider.deinit();
    try expectHas(wider.text, "shard 2: 1 files, 1 tests, 3 s: -Dtest-filter=far_tests");
    try expectLacks(wider.text, "shard 3: ");
    try expectHas(wider.text, "left out: 1 test file, 1 test: slow_tests (700 s)");

    // Three processes in one shard hold the two, and leave slow_tests out as well.
    const one = try planIn(&engine_tree, &.{ "--tier", "engine", "--shards", "4", "--procs", "3", "--budget", "7", "--weights", "weights.tsv", "src/leaf.zig" });
    defer one.deinit();
    try expectHas(one.text, "shard 1: 2 files, 2 tests, 5 s:");
    try expectLacks(one.text, "shard 2: ");
}

test "graph plan: with a budget, a file of many short tests runs as far as there is time in a process of its own" {
    // many_tests takes 8 s of the 7 a process has, in ten tests: what has started when the time
    // is up ends soon.
    const many = [_]test_tree.File{
        .{ "src/pen.zig", "pub fn down() u8 {\n    return 1;\n}\n" },
        .{ "src/easel.zig", "const pen = @import(\"pen.zig\");\npub fn paint() u8 {\n    return pen.down();\n}\n" },
        .{ "src/many_tests.zig", "const easel = @import(\"easel.zig\");\n" ++ comptime blk: {
            var text: []const u8 = "";
            for (0..10) |n| text = text ++ std.fmt.comptimePrint("test \"stroke {d}\" {{\n    _ = easel.paint();\n}}\n", .{n});
            break :blk text;
        } },
        .{ "weights.tsv", "8000000000\tmany_tests\n" },
    };
    const answer = try planWith(&many, &.{ "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/pen.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 1 files, 10 tests, 7 s: -Dtest-filter=many_tests");
    try expectLacks(answer.text, "left out");
}

test "graph plan: with a budget, a test file named like the change is as near as an importer, and the nearest run as long as there is time" {
    // draw_slowly_tests is 2 imports from draw_pen.zig, as is far_tests; its name begins as the
    // changed file's does. It takes 700 s and one process has 7: it goes in, and is cut.
    const family = [_]test_tree.File{
        .{ "src/draw_pen.zig", "pub fn down() u8 {\n    return 1;\n}\n" },
        .{ "src/easel.zig", "const pen = @import(\"draw_pen.zig\");\npub fn paint() u8 {\n    return pen.down();\n}\n" },
        .{ "src/draw_slowly_tests.zig", "const easel = @import(\"easel.zig\");\ntest \"it paints slowly\" {\n    _ = easel.paint();\n}\n" },
        .{ "src/far_tests.zig", "const easel = @import(\"easel.zig\");\ntest \"it paints far\" {\n    _ = easel.paint();\n}\n" },
        .{ "src/pen_tests.zig", "const pen = @import(\"draw_pen.zig\");\ntest \"the pen goes down\" {\n    _ = pen.down();\n}\n" },
        .{ "weights.tsv", "3000000000\tpen_tests\n700000000000\tdraw_slowly_tests\n1000000000\tfar_tests\n" },
    };
    const answer = try planWith(&family, &.{ "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/draw_pen.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 2 files, 2 tests, 7 s: -Dtest-filter=pen_tests -Dtest-filter=draw_slowly_tests\n");
    try expectHas(answer.text, "left out: 1 test file, 1 test: far_tests (1 s)");
}

test "graph plan: with a budget, a changed test file goes in when no time is left too, as its new tests run before all others" {
    // slow_tests and long_tests are in the change, and one process has 7 s: slow_tests takes 9.
    const changed = [_]test_tree.File{
        .{ "src/pen.zig", "pub fn down() u8 {\n    return 1;\n}\n" },
        .{ "src/slow_tests.zig", "const pen = @import(\"pen.zig\");\ntest \"slow\" {\n    _ = pen.down();\n}\n" },
        .{ "src/long_tests.zig", "const pen = @import(\"pen.zig\");\ntest \"long\" {\n    _ = pen.down();\n}\n" },
        .{ "src/near_tests.zig", "const pen = @import(\"pen.zig\");\ntest \"near\" {\n    _ = pen.down();\n}\n" },
        .{ "weights.tsv", "9000000000\tslow_tests\n12000000000\tlong_tests\n1000000000\tnear_tests\n" },
    };
    const answer = try planWith(&changed, &.{ "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/pen.zig", "src/slow_tests.zig", "src/long_tests.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 2 files, 2 tests, 7 s: -Dtest-filter=slow_tests -Dtest-filter=long_tests\n");
    try expectHas(answer.text, "left out: 1 test file, 1 test: near_tests (1 s)");
}

test "graph plan: a test file that runs whatever the change is goes first, and brings nothing that is named like it" {
    // list_tests always runs. list_slowly_tests is 2 imports from the change, as far_tests is, and
    // takes 700 s: named like a changed file it would go in and leave no time for far_tests.
    const listed = [_]test_tree.File{
        .{ "src/pen.zig", "pub fn down() u8 {\n    return 1;\n}\n" },
        .{ "src/easel.zig", "const pen = @import(\"pen.zig\");\npub fn paint() u8 {\n    return pen.down();\n}\n" },
        .{ "src/list_tests.zig", "test \"the list is whole\" {}\n" },
        .{ "src/list_slowly_tests.zig", "const easel = @import(\"easel.zig\");\ntest \"it lists slowly\" {\n    _ = easel.paint();\n}\n" },
        .{ "src/far_tests.zig", "const easel = @import(\"easel.zig\");\ntest \"it paints far\" {\n    _ = easel.paint();\n}\n" },
        .{ "src/pen_tests.zig", "const pen = @import(\"pen.zig\");\ntest \"the pen goes down\" {\n    _ = pen.down();\n}\n" },
        .{ "weights.tsv", "1000000000\tlist_tests\n1000000000\tpen_tests\n700000000000\tlist_slowly_tests\n2000000000\tfar_tests\n" },
    };
    const flags = [_][]const u8{ "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv" };
    const answer = try planWith(&listed, &(flags ++ [_][]const u8{ "--also", "src/list_tests.zig", "src/pen.zig" }));
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file and 1 always run reach 4 of ");
    try expectHas(answer.text, "shard 1: 3 files, 3 tests, 4 s: -Dtest-filter=list_tests -Dtest-filter=pen_tests -Dtest-filter=far_tests\n");
    try expectHas(answer.text, "left out: 1 test file, 1 test: list_slowly_tests (700 s)");

    // A changed test file nobody has timed passes for quick, and still comes after it.
    const untimed = listed[0 .. listed.len - 1].* ++ [_]test_tree.File{.{ "weights.tsv", "1000000000\tlist_tests\n" }};
    const slow = try planWith(&untimed, &(flags ++ [_][]const u8{ "--also", "src/list_tests.zig", "src/pen_tests.zig" }));
    defer slow.deinit();
    try std.testing.expectEqual(@as(u8, 0), slow.code);
    try expectHas(slow.text, ": -Dtest-filter=list_tests -Dtest-filter=pen_tests\n");

    // One that is not there would go unrun without a word.
    const gone = try planWith(&listed, &(flags ++ [_][]const u8{ "--also", "src/gone_tests.zig", "src/pen.zig" }));
    defer gone.deinit();
    try std.testing.expectEqual(@as(u8, 2), gone.code);
    try expectHas(gone.text, "src/gone_tests.zig is none");
}

test "graph plan: a test file made into several stays as near as it was" {
    // The surfaces' tools are 2 imports from pen.zig, and so is every file of theirs, also the one
    // whose tools come from the second. far_tests is 3 away and quicker than all of them.
    const surfaces = [_]test_tree.File{
        .{ "src/pen.zig", "pub fn down() u8 {\n    return 1;\n}\n" },
        .{ "src/easel.zig", "const pen = @import(\"pen.zig\");\npub fn paint() u8 {\n    return pen.down();\n}\n" },
        .{ "src/wall.zig", "const easel = @import(\"easel.zig\");\npub fn hang() u8 {\n    return easel.paint();\n}\n" },
        .{ "src/surface_tests.zig", "const easel = @import(\"easel.zig\");\npub fn same() !void {\n    _ = easel.paint();\n}\ntest \"flat\" {\n    try same();\n}\n" },
        .{ "src/surface_deep_tests.zig", "const surface = @import(\"surface_tests.zig\");\npub fn deep() !void {\n    try surface.same();\n}\ntest \"deep\" {\n    try deep();\n}\n" },
        .{ "src/surface_worn_tests.zig", "const deep = @import(\"surface_deep_tests.zig\");\ntest \"worn\" {\n    try deep.deep();\n}\n" },
        .{ "src/far_tests.zig", "const wall = @import(\"wall.zig\");\ntest \"it hangs\" {\n    _ = wall.hang();\n}\n" },
        .{ "weights.tsv", "2000000000\tsurface_tests\n2000000000\tsurface_deep_tests\n2000000000\tsurface_worn_tests\n1000000000\tfar_tests\n" },
    };
    const answer = try planWith(&surfaces, &.{ "--shards", "1", "--procs", "1", "--budget", "6", "--weights", "weights.tsv", "src/pen.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 3 files, 3 tests, 6 s: -Dtest-filter=surface_deep_tests -Dtest-filter=surface_tests -Dtest-filter=surface_worn_tests\n");
    try expectHas(answer.text, "left out: 1 test file, 1 test: far_tests (1 s)");
}

test "graph plan: with a budget, a test that asks a changed file's type for its fields comes before the other importers" {
    // All three import shape.zig and there is time for one: the two others are quicker.
    const shapes = [_]test_tree.File{
        .{ "src/shape.zig", "pub const Shape = struct {\n    sides: u8 = 3,\n};\npub const Hue = enum { red, blue };\npub fn area() u8 {\n    return 1;\n}\n" },
        .{ "src/quick_tests.zig", "const shape = @import(\"shape.zig\");\ntest \"quick\" {\n    _ = shape.area();\n}\n" },
        .{ "src/fields_tests.zig", "const std = @import(\"std\");\nconst shape = @import(\"shape.zig\");\ntest \"knows every field\" {\n    _ = std.meta.fieldNames(shape.Shape);\n}\n" },
        .{ "src/tags_tests.zig", "const T = @import(\"shape.zig\").Shape;\nconst Hue = enum { mine };\ntest \"its own Hue, not the shape's\" {\n    _ = @typeInfo(T);\n    _ = @typeInfo(Hue);\n}\n" },
        .{ "weights.tsv", "1000000000\tquick_tests\n4000000000\tfields_tests\n2000000000\ttags_tests\n" },
    };
    const args = [_][]const u8{ "--shards", "1", "--procs", "1", "--budget", "4", "--weights", "weights.tsv" };
    const answer = try planWith(&shapes, &(args ++ .{"src/shape.zig"}));
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 1 files, 1 tests, 4 s: -Dtest-filter=fields_tests\n");
    // A change that doesn't reach the type leaves them as far as they were.
    const other = try planWith(&shapes, &(args ++ .{"src/leaf.zig"}));
    defer other.deinit();
    try expectLacks(other.text, "fields_tests");
}

test "graph plan: --tier all plans both tiers' test files together, the nearest first" {
    // leaf_tests, mid_tests and lazy_tests are the core tier's, one or two imports away; the
    // engine's own test block names core.zig, as src/engine.zig does.
    const both = comptime blk: {
        var files = engine_tree;
        for (&files) |*file| if (std.mem.eql(u8, file[0], "src/engine.zig")) {
            file[1] = file[1][0 .. file[1].len - "}\n".len] ++ "    _ = @import(\"core.zig\");\n}\n";
        };
        break :blk files;
    };
    const answer = try planIn(&both, &.{ "--tier", "all", "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/leaf.zig" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "plan: 1 changed file reach 6 of 10 test files, 7 of 11 named tests in `test:all`");
    try expectHas(answer.text, "shard 1: 4 files, 5 tests, 5 s: -Dtest-filter=leaf_tests -Dtest-filter=lazy_tests -Dtest-filter=mid_tests -Dtest-filter=draw_tests");
    try expectHas(answer.text, "left out: 2 test files, 2 tests: slow_tests (700 s), far_tests (3 s)");
    try expectLacks(answer.text, "fuzz:");
}

test "graph plan: a change to a test file runs it, not what imports the file that names it" {
    // core.zig names each test file in its `test {}` block, which only puts it in the binary.
    const named = try plan(true, &.{ "--shards", "1", "src/leaf_tests.zig" });
    defer named.deinit();
    try expectHas(named.text, "plan: 1 changed file reach 1 of 6 test files, 2 of 7 named tests");
    try expectHas(named.text, "-Dtest-filter=leaf_tests");

    // What only a file's own named tests use reaches those tests, and none of its importers'.
    const rig = .{ "src/rig.zig", "pub fn ready() bool {\n    return true;\n}\n" };
    const host = .{ "src/host_tests.zig", "const rig = @import(\"rig.zig\");\npub fn four() u8 {\n    return 4;\n}\ntest \"the host is ready\" {\n    _ = rig.ready();\n}\n" };
    const user_tests = .{ "src/user_tests.zig", "const host = @import(\"host_tests.zig\");\ntest \"the user of the host\" {\n    _ = host.four();\n}\n" };
    const by_tests = try planWith(&.{ rig, host, user_tests }, &.{ "--shards", "1", "src/rig.zig" });
    defer by_tests.deinit();
    try expectHas(by_tests.text, "plan: 1 changed file reach 1 of ");
    try expectLacks(by_tests.text, "user_tests");
    const by_code = try planWith(&.{ rig, host, user_tests }, &.{ "--shards", "1", "src/host_tests.zig" });
    defer by_code.deinit();
    try expectHas(by_code.text, "-Dtest-filter=user_tests");
}

test "graph plan: with a budget, a scan of the source tree is as near as an importer, and a path the graph cannot follow leaves the near ones first" {
    // scan_tests opens all of src/, so it reads leaf.zig itself; note_tests only names another path.
    const scan = .{ "src/scan_tests.zig", "const std = @import(\"std\");\ntest \"no file under src calls exit\" {\n    _ = try std.Io.Dir.cwd().openDir(std.testing.io, \"src\", .{ .iterate = true });\n}\n" };
    const note = .{ "src/note_tests.zig", "test \"a project has a src/ of its own\" {\n    _ = \"src/root.zig\";\n}\n" };
    const weights = .{ "weights.tsv", "1000000000\tleaf_tests\n2000000000\tscan_tests\n1000000000\tnote_tests\n1000000000\tother_tests\n" };
    const near = try planWith(&.{ scan, note, weights }, &.{ "--shards", "1", "--procs", "1", "--budget", "30", "--weights", "weights.tsv", "src/leaf.zig" });
    defer near.deinit();
    try expectHas(near.text, "plan: 1 changed file reach 5 of 8 test files");
    try expectHas(near.text, " -Dtest-filter=leaf_tests -Dtest-filter=scan_tests -Dtest-filter=lazy_tests -Dtest-filter=mid_tests -Dtest-filter=note_tests\n");

    // build.zig can reach anything: all of them, but leaf.zig's own still first.
    const all = try planWith(&.{ scan, note, weights }, &.{ "--shards", "1", "--procs", "1", "--budget", "3", "--weights", "weights.tsv", "build.zig", "src/leaf.zig" });
    defer all.deinit();
    try expectHas(all.text, "plan: everything (build.zig is not Zig source under src/ that the graph follows): 8 test files");
    try expectHas(all.text, " -Dtest-filter=leaf_tests -Dtest-filter=scan_tests\n");
}

test "graph plan: --json names what a budget left out, and a weights file that is gone is refused" {
    const answer = try planIn(&engine_tree, &.{ "--json", "--tier", "engine", "--shards", "1", "--procs", "1", "--budget", "7", "--weights", "weights.tsv", "src/leaf.zig" });
    defer answer.deinit();
    try expectHas(answer.text, "\"shards\":[{\"tests\":1,\"files\":1,\"seconds\":5,\"filters\":[\"draw_tests\"]}]");
    try expectHas(answer.text, "\"left_out\":[\"src/slow_tests.zig\",\"src/far_tests.zig\"]");

    const gone = try planIn(&engine_tree, &.{ "--tier", "engine", "--budget", "7", "--weights", "gone.tsv", "src/leaf.zig" });
    defer gone.deinit();
    try std.testing.expectEqual(@as(u8, 2), gone.code);
    try expectHas(gone.text, "graph: cannot read the weights file gone.tsv");
}

test "graph plan: with weights, the shards of the core tier hold about the same time, not the same number of tests" {
    // leaf_tests has two tests and the other five files one each: by count it is dealt first, by
    // weight other_tests is, and it has a shard to itself.
    const weighed = tree(true, "") ++ [_]test_tree.File{.{ "weights.tsv", "60000000000\tother_tests\n" }};
    const answer = try planIn(&weighed, &.{ "--shards", "2", "--weights", "weights.tsv" });
    defer answer.deinit();
    try std.testing.expectEqual(@as(u8, 0), answer.code);
    try expectHas(answer.text, "shard 1: 1 files, 1 tests, 60 s: -Dtest-filter=other_tests");
    try expectHas(answer.text, "shard 2: 5 files, 6 tests, 0 s:");
}
