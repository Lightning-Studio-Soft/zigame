//! `plan [--shards N] [--shard-tests M] [changed file …]`: what CI runs of the
//! core tier, as `-Dtest-filter` words split into shards of about the same
//! number of tests: as many as hold M tests each, up to N (docs/TESTING.md ->
//! "CI"). With no file, every test file the tier compiles; given the files a
//! change touches, the test files that import one of them at any depth, and
//! the fuzz targets that do. A path the graph cannot follow (not Zig under
//! src/, or not in the tree) asks for everything.
//!
//! A test file that a filtered build cannot find ("A test file a filter cannot
//! find") would be left out of every shard without a word said, so the plan
//! refuses to be made while one is selected, and names it.
const std = @import("std");
const cli = @import("cli.zig");
const names = @import("names.zig");
const reach_mod = @import("reach.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const build_modules = @import("modules.zig");
const none = extract.none;

/// Where the fuzz targets live: one file per parser (or a few), each reached
/// from `src/fuzz/targets.zig`.
const fuzz_targets_dir = "src/fuzz/targets/";

const TestFile = struct {
    file: u32,
    tests: usize,
    words: []const []const u8,
};

const Shard = struct {
    tests: usize = 0,
    files: std.ArrayList(u32) = .empty,
};

pub fn plan(ctx: cli.Context, args: []const []const u8) !u8 {
    var most_shards: usize = 4;
    var shard_tests: usize = 1;
    var changed: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const shards_flag = std.mem.eql(u8, args[i], "--shards");
        if (shards_flag or std.mem.eql(u8, args[i], "--shard-tests")) {
            i += 1;
            const n = if (i < args.len) std.fmt.parseInt(usize, args[i], 10) catch 0 else 0;
            if (n == 0 or (shards_flag and n > 64)) {
                try ctx.out.print("graph: {s} needs a number from 1{s}\n", .{ args[i - 1], if (shards_flag) " to 64" else "" });
                return 2;
            }
            if (shards_flag) most_shards = n else shard_tests = n;
        } else {
            try changed.append(ctx.arena, args[i]);
        }
    }

    const all_tiers = try reach_mod.tiers(ctx);
    const tier = for (all_tiers) |t| {
        if (std.mem.eql(u8, ctx.index.files[t.root].path, "src/core.zig")) break t;
    } else {
        try ctx.out.writeAll("graph: plan needs src/core.zig, the core tier's root\n");
        return 2;
    };
    const reach = try reach_mod.from(ctx.arena, ctx.index, tier.root, .all);
    const strong = try reach_mod.from(ctx.arena, ctx.index, tier.root, .strong);

    // Every named test the tier's binary holds, as the filter sees its name.
    var tier_names: std.ArrayList([]const u8) = .empty;
    var tier_owner: std.ArrayList(u32) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        if (!reach.reached[fi]) continue;
        for (file.outline.decls) |decl| {
            if (decl.kind != .test_named and decl.kind != .decltest) continue;
            try tier_names.append(ctx.arena, try reach_mod.qualifiedTestName(ctx.arena, tier.dir, file.path, decl));
            try tier_owner.append(ctx.arena, @intCast(fi));
        }
    }

    // The test files and their words.
    var test_files: std.ArrayList(TestFile) = .empty;
    var named_total: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (!reach.reached[fi]) continue;
        const n = namedTests(file);
        if (n == 0) continue;
        named_total += n;
        try test_files.append(ctx.arena, .{ .file = @intCast(fi), .tests = n, .words = try wordsFor(ctx, tier, @intCast(fi), n, tier_names.items, tier_owner.items) });
    }

    // What the change reaches: every file that imports a changed one, at any depth.
    var everything_reason: ?[]const u8 = if (changed.items.len == 0) "no changed file was given" else null;
    var closure: []bool = &.{};
    if (everything_reason == null) {
        closure = try ctx.arena.alloc(bool, ctx.index.files.len);
        @memset(closure, false);
        var queue: std.ArrayList(u32) = .empty;
        for (changed.items) |path| {
            // The core module's own Zig is followed through its imports. A file under
            // src/ that is not Zig is followed through the Zig files that embed it; one
            // nothing embeds (a C source build.zig compiles, a note) and anything else
            // build.zig hands the module (the fuzz corpus, the docs) plans everything.
            const under = isUnder(path, tier.dir);
            const seeds: []const u32 = if (!under)
                &.{}
            else if (std.mem.endsWith(u8, path, ".zig"))
                if (ctx.index.find(path)) |fi| try ctx.arena.dupe(u32, &.{fi}) else &.{}
            else
                try embeddersOf(ctx, tier.dir, path);
            if (seeds.len == 0) {
                const embeddable = under and !std.mem.endsWith(u8, path, ".zig");
                everything_reason = try std.fmt.allocPrint(ctx.arena, "{s} is not Zig source under {s}/ that the graph follows{s}", .{ path, tier.dir, if (embeddable) ", nor a file one embeds" else "" });
                break;
            }
            for (seeds) |fi| if (!closure[fi]) {
                closure[fi] = true;
                try queue.append(ctx.arena, fi);
            };
        }
        if (everything_reason == null) {
            const importers = try reverseEdges(ctx);
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                for (importers[queue.items[head]].items) |from| {
                    if (closure[from]) continue;
                    closure[from] = true;
                    try queue.append(ctx.arena, from);
                }
            }
            // A test that reads the source tree when it runs (a scan of every file
            // under src/) can fail on any change, imported or not.
            for (test_files.items) |tf| if (readsTree(ctx, tier.dir, ctx.index.files[tf.file].path)) {
                closure[tf.file] = true;
            };
        }
    }
    const everything = everything_reason != null;

    var selected: std.ArrayList(TestFile) = .empty;
    var selected_tests: usize = 0;
    for (test_files.items) |tf| {
        if (!everything and !closure[tf.file]) continue;
        try selected.append(ctx.arena, tf);
        selected_tests += tf.tests;
    }

    // A test file a filtered build cannot find: refuse.
    var unfindable: std.ArrayList(u32) = .empty;
    for (selected.items) |tf| if (!strong.has(tf.file)) try unfindable.append(ctx.arena, tf.file);

    // The shards: the largest file first, into the shard with the fewest tests.
    // As many shards as hold `--shard-tests` tests each, up to `--shards`; none
    // when no test file is selected (an empty list of filters would run them all).
    const shard_count = @min(most_shards, std.math.divCeil(usize, selected_tests, shard_tests) catch unreachable);
    const shards = try ctx.arena.alloc(Shard, shard_count);
    for (shards) |*s| s.* = .{};
    const order = try ctx.arena.dupe(TestFile, selected.items);
    std.mem.sort(TestFile, order, ctx, struct {
        fn lessThan(c: cli.Context, a: TestFile, b: TestFile) bool {
            if (a.tests != b.tests) return a.tests > b.tests;
            return std.mem.lessThan(u8, c.index.files[a.file].path, c.index.files[b.file].path);
        }
    }.lessThan);
    for (order) |tf| {
        var lightest: usize = 0;
        for (shards, 0..) |s, si| if (s.tests < shards[lightest].tests) {
            lightest = si;
        };
        shards[lightest].tests += tf.tests;
        try shards[lightest].files.append(ctx.arena, tf.file);
    }

    // The fuzz targets the change reaches.
    var fuzz: std.ArrayList([]const u8) = .empty;
    var fuzz_total: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (!std.mem.startsWith(u8, file.path, fuzz_targets_dir)) continue;
        if (std.mem.eql(u8, file.path, fuzz_targets_dir ++ "common.zig")) continue;
        fuzz_total += 1;
        if (everything or closure[fi]) try fuzz.append(ctx.arena, file.path);
    }

    const words_of = struct {
        fn get(files: []const TestFile, file: u32) []const []const u8 {
            for (files) |tf| if (tf.file == file) return tf.words;
            return &.{};
        }
    }.get;

    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("tier");
        try json.write(tier.label);
        try json.objectField("everything");
        try json.write(everything);
        try json.objectField("reason");
        try json.write(everything_reason orelse try std.fmt.allocPrint(ctx.arena, "{d} changed file{s} reach {d} of {d} test files", .{ changed.items.len, names.plural(changed.items.len), selected.items.len, test_files.items.len }));
        try json.objectField("test_files");
        try json.write(test_files.items.len);
        try json.objectField("named_tests");
        try json.write(named_total);
        try json.objectField("selected_files");
        try json.write(selected.items.len);
        try json.objectField("selected_tests");
        try json.write(selected_tests);
        try json.objectField("unfindable");
        try json.beginArray();
        for (unfindable.items) |fi| try json.write(ctx.index.files[fi].path);
        try json.endArray();
        try json.objectField("shards");
        try json.beginArray();
        for (shards) |s| {
            try json.beginObject();
            try json.objectField("tests");
            try json.write(s.tests);
            try json.objectField("files");
            try json.write(s.files.items.len);
            try json.objectField("filters");
            try json.beginArray();
            for (s.files.items) |fi| for (words_of(selected.items, fi)) |word| try json.write(word);
            try json.endArray();
            try json.endObject();
        }
        try json.endArray();
        try json.objectField("fuzz_targets");
        try json.write(fuzz.items);
        try json.objectField("fuzz_total");
        try json.write(fuzz_total);
        try json.endObject();
        try ctx.out.writeByte('\n');
    } else {
        const tests_text = try cli.thousands(ctx.arena, named_total);
        if (everything) {
            try ctx.out.print("plan: everything ({s}): {d} test files, {s} named tests in core `test`\n", .{ everything_reason.?, test_files.items.len, tests_text });
        } else {
            try ctx.out.print("plan: {d} changed file{s} reach {d} of {d} test files, {d} of {s} named tests in core `test`\n", .{ changed.items.len, names.plural(changed.items.len), selected.items.len, test_files.items.len, selected_tests, tests_text });
        }
        for (shards, 1..) |s, n| {
            try ctx.out.print("  shard {d}: {d} files, {d} tests:", .{ n, s.files.items.len, s.tests });
            var shown: usize = 0;
            outer: for (s.files.items) |fi| for (words_of(selected.items, fi)) |word| {
                if (shown == 6) {
                    try ctx.out.writeAll(" …");
                    break :outer;
                }
                try ctx.out.print(" -Dtest-filter={s}", .{word});
                shown += 1;
            };
            try ctx.out.writeByte('\n');
        }
        try ctx.out.print("  fuzz: {d} of {d} targets", .{ fuzz.items.len, fuzz_total });
        for (fuzz.items[0..@min(fuzz.items.len, 8)]) |path| try ctx.out.print(" {s}", .{std.fs.path.basenamePosix(path)});
        try ctx.out.writeByte('\n');
    }

    if (unfindable.items.len > 0) {
        try ctx.out.print("plan: {d} test file{s} a filtered build cannot find, so no shard would run {s}:\n", .{ unfindable.items.len, names.plural(unfindable.items.len), if (unfindable.items.len == 1) "it" else "them" });
        for (unfindable.items) |fi| try ctx.out.print("  {s}: {s}\n", .{ ctx.index.files[fi].path, try reach.chain(ctx.arena, ctx.index, fi) });
        try ctx.out.writeAll("  name each in a `test {}` block a root reaches (docs/TESTING.md -> \"A test file a filter cannot find\")\n");
        return 1;
    }
    return 0;
}

fn namedTests(file: index_mod.File) usize {
    var count: usize = 0;
    for (file.outline.decls) |decl| count += @intFromBool(decl.kind == .test_named or decl.kind == .decltest);
    return count;
}

/// The words that select exactly this file's named tests in the tier: its stem
/// when that matches them and nothing else, else its dotted path with `.test`
/// (and `.decltest` when it has those), which can only match here.
fn wordsFor(ctx: cli.Context, tier: reach_mod.Tier, file: u32, n: usize, tier_names: []const []const u8, tier_owner: []const u32) ![]const []const u8 {
    const path = ctx.index.files[file].path;
    const base = std.fs.path.basenamePosix(path);
    const stem = base[0 .. base.len - ".zig".len];
    var total: usize = 0;
    var here: usize = 0;
    for (tier_names, tier_owner) |name, owner| {
        if (std.mem.indexOf(u8, name, stem) == null) continue;
        total += 1;
        here += @intFromBool(owner == file);
    }
    if (total == n and here == n) return ctx.arena.dupe([]const u8, &.{stem});

    var rel = path;
    if (tier.dir.len > 0 and std.mem.startsWith(u8, rel, tier.dir) and rel.len > tier.dir.len and rel[tier.dir.len] == '/') rel = rel[tier.dir.len + 1 ..];
    const dotted = try ctx.arena.dupe(u8, rel[0 .. rel.len - ".zig".len]);
    std.mem.replaceScalar(u8, dotted, '/', '.');
    var words: std.ArrayList([]const u8) = .empty;
    var named = false;
    var decltest = false;
    for (ctx.index.files[file].outline.decls) |decl| {
        named = named or decl.kind == .test_named;
        decltest = decltest or decl.kind == .decltest;
    }
    if (named) try words.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}.test", .{dotted}));
    if (decltest) try words.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s}.decltest", .{dotted}));
    return words.items;
}

/// Per file, the files that import it: each `@import` of a path, and of a
/// module build.zig makes from one of our files.
fn reverseEdges(ctx: cli.Context) ![]std.ArrayList(u32) {
    const edges = try ctx.arena.alloc(std.ArrayList(u32), ctx.index.files.len);
    for (edges) |*e| e.* = .empty;
    const mods = try build_modules.list(ctx);
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.imports, file.targets) |import, target| {
            if (target != none) {
                try edges[target].append(ctx.arena, @intCast(fi));
                continue;
            }
            for (mods) |m| {
                if (!std.mem.eql(u8, import.path, m.name)) continue;
                const to = ctx.index.find(m.path) orelse continue;
                try edges[to].append(ctx.arena, @intCast(fi));
            }
        }
    }
    return edges;
}

/// The Zig files under `dir`/ whose `@embedFile` names `path` (repository-relative,
/// a file under `dir`/ that is not Zig). An embed's path is relative to its file.
fn embeddersOf(ctx: cli.Context, dir: []const u8, path: []const u8) ![]const u32 {
    var found: std.ArrayList(u32) = .empty;
    for (ctx.index.files, 0..) |file, fi| {
        if (!isUnder(file.path, dir) or !std.mem.endsWith(u8, file.path, ".zig")) continue;
        const text = ctx.source(file.path) orelse continue;
        const from = std.fs.path.dirnamePosix(file.path) orelse "";
        const opener = "@embedFile(\"";
        var rest: []const u8 = text;
        while (std.mem.indexOf(u8, rest, opener)) |at| {
            rest = rest[at + opener.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            const resolved = try std.fs.path.resolvePosix(ctx.arena, &.{ from, rest[0..end] });
            if (std.mem.eql(u8, resolved, path)) {
                try found.append(ctx.arena, @intCast(fi));
                break;
            }
        }
    }
    return found.items;
}

/// Whether the file names `dir` or a path under it in a string: a test that
/// opens the source tree when it runs (`openDir(io, "src", …)`), which an
/// import graph cannot see.
fn readsTree(ctx: cli.Context, dir: []const u8, path: []const u8) bool {
    const text = ctx.source(path) orelse return false;
    var rest: []const u8 = text;
    while (std.mem.indexOfScalar(u8, rest, '"')) |at| {
        rest = rest[at + 1 ..];
        if (!std.mem.startsWith(u8, rest, dir)) continue;
        const after = rest[dir.len..];
        if (after.len > 0 and (after[0] == '"' or after[0] == '/')) return true;
    }
    return false;
}

fn isUnder(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}
