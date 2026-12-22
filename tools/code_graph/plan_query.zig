//! `plan [--tier core|engine] [--shards N] [--shard-tests M] [--weights f]
//! [--budget S] [--procs P] [changed file …]`: what CI runs of a test tier, as
//! `-Dtest-filter` words split into shards of about the same number of tests,
//! or with a weights file of about the same time: as many as hold M tests each,
//! up to N (docs/TESTING.md -> "CI"). With no file, every test file the tier
//! compiles; given the files a change touches, the test files that import one
//! of them at any depth, and the fuzz targets that do. A path the graph cannot
//! follow (not Zig under src/, or not in the tree) asks for everything.
//!
//! `--tier engine` plans the test files that only the engine's binary holds
//! (`test:all`, which needs a GPU), not the core tier's. They take hours on a
//! software GPU, so a check that must answer in minutes gives a `--budget`: the
//! seconds each of a shard's P processes may run by the weights file. The test
//! files nearest the change, by the imports between them, go in first, the
//! cheapest first among equals, until no more fit; the rest are named as left
//! out, for the run that has the time.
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

/// A test file that no line of the weights file names costs this much a test:
/// the files keep every one that takes a tenth of a second or more.
const unweighed_test_ns = 20 * std.time.ns_per_ms;

/// Not reached by the change.
const unreached = std.math.maxInt(u32);
/// Reached by reading the source tree when it runs, not by an import: the
/// farthest a test file can be.
const by_reading = unreached - 1;

const TestFile = struct {
    file: u32,
    tests: usize,
    words: []const []const u8,
    /// What it takes to run, by the weights file.
    ns: u64,
};

const Shard = struct {
    tests: usize = 0,
    files: std.ArrayList(u32) = .empty,
    /// What its slowest process runs, by the weights file.
    ns: u64 = 0,
};

const Options = struct {
    engine: bool = false,
    shards: usize = 4,
    shard_tests: usize = 1,
    weights: ?[]const u8 = null,
    budget_ns: ?u64 = null,
    procs: usize = 4,
    changed: []const []const u8 = &.{},

    /// Null when it said what is wrong with them.
    fn parse(ctx: cli.Context, args: []const []const u8) !?Options {
        var options: Options = .{};
        var changed: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (!std.mem.startsWith(u8, flag, "--")) {
                try changed.append(ctx.arena, flag);
                continue;
            }
            i += 1;
            const value = if (i < args.len) args[i] else "";
            if (std.mem.eql(u8, flag, "--tier")) {
                options.engine = std.mem.eql(u8, value, "engine");
                if (options.engine or std.mem.eql(u8, value, "core")) continue;
                try ctx.out.writeAll("graph: --tier needs core or engine\n");
                return null;
            }
            if (std.mem.eql(u8, flag, "--weights")) {
                options.weights = value;
                continue;
            }
            const most: usize = if (std.mem.eql(u8, flag, "--shards") or std.mem.eql(u8, flag, "--procs")) 64 else std.math.maxInt(u32);
            const n = std.fmt.parseInt(usize, value, 10) catch 0;
            if (n == 0 or n > most) {
                try ctx.out.print("graph: {s} needs a number from 1{s}\n", .{ flag, if (most == 64) " to 64" else "" });
                return null;
            }
            if (std.mem.eql(u8, flag, "--shards")) {
                options.shards = n;
            } else if (std.mem.eql(u8, flag, "--shard-tests")) {
                options.shard_tests = n;
            } else if (std.mem.eql(u8, flag, "--procs")) {
                options.procs = n;
            } else if (std.mem.eql(u8, flag, "--budget")) {
                options.budget_ns = @as(u64, n) * std.time.ns_per_s;
            } else {
                try ctx.out.print("graph: plan has no {s}\n", .{flag});
                return null;
            }
        }
        options.changed = changed.items;
        return options;
    }
};

pub fn plan(ctx: cli.Context, args: []const []const u8) !u8 {
    const options = try Options.parse(ctx, args) orelse return 2;
    const changed = options.changed;
    var weights: ?std.StringHashMapUnmanaged(u64) = null;
    if (options.weights) |path| weights = try readWeights(ctx, path) orelse return 2;

    const all_tiers = try reach_mod.tiers(ctx);
    const root_path = if (options.engine) "src/engine.zig" else "src/core.zig";
    const tier = for (all_tiers) |t| {
        if (std.mem.eql(u8, ctx.index.files[t.root].path, root_path)) break t;
    } else {
        try ctx.out.print("graph: plan needs {s}, the tier's root\n", .{root_path});
        return 2;
    };
    const reach = try reach_mod.from(ctx.arena, ctx.index, tier.root, .all);
    const strong = try reach_mod.from(ctx.arena, ctx.index, tier.root, .strong);
    // The engine's binary holds the core tier's test files too, which `core` plans.
    const core: ?reach_mod.Reach = if (!options.engine) null else for (all_tiers) |t| {
        if (std.mem.eql(u8, ctx.index.files[t.root].path, "src/core.zig")) break try reach_mod.from(ctx.arena, ctx.index, t.root, .all);
    } else null;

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
        if (core) |c| if (c.has(@intCast(fi))) continue;
        const n = namedTests(file);
        if (n == 0) continue;
        named_total += n;
        const weighed = if (weights) |w| w.get(try dottedPath(ctx, tier, @intCast(fi))) else null;
        try test_files.append(ctx.arena, .{
            .file = @intCast(fi),
            .tests = n,
            .words = try wordsFor(ctx, tier, @intCast(fi), n, tier_names.items, tier_owner.items),
            .ns = weighed orelse n * unweighed_test_ns,
        });
    }

    // What the change reaches: every file that imports a changed one, at any
    // depth, and how many imports away it is.
    var everything_reason: ?[]const u8 = if (changed.len == 0) "no changed file was given" else null;
    const distance = try ctx.arena.alloc(u32, ctx.index.files.len);
    @memset(distance, unreached);
    if (everything_reason == null) {
        var queue: std.ArrayList(u32) = .empty;
        for (changed) |path| {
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
            for (seeds) |fi| if (distance[fi] == unreached) {
                distance[fi] = 0;
                try queue.append(ctx.arena, fi);
            };
        }
        if (everything_reason == null) {
            const importers = try reverseEdges(ctx);
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                const at = queue.items[head];
                for (importers[at].items) |from| {
                    if (distance[from] != unreached) continue;
                    distance[from] = distance[at] + 1;
                    try queue.append(ctx.arena, from);
                }
            }
            // A test that reads the source tree when it runs (a scan of every file
            // under src/) can fail on any change, imported or not.
            for (test_files.items) |tf| if (distance[tf.file] == unreached and readsTree(ctx, tier.dir, ctx.index.files[tf.file].path)) {
                distance[tf.file] = by_reading;
            };
        }
    }
    const everything = everything_reason != null;
    if (everything) @memset(distance, 0);

    var selected: std.ArrayList(TestFile) = .empty;
    var selected_tests: usize = 0;
    for (test_files.items) |tf| {
        if (distance[tf.file] == unreached) continue;
        try selected.append(ctx.arena, tf);
        selected_tests += tf.tests;
    }

    // A test file a filtered build cannot find: refuse.
    var unfindable: std.ArrayList(u32) = .empty;
    for (selected.items) |tf| if (!strong.has(tf.file)) try unfindable.append(ctx.arena, tf.file);

    var left_out: std.ArrayList(TestFile) = .empty;
    const shards = if (options.budget_ns) |budget|
        try fitBudget(ctx, options, selected.items, distance, budget, &left_out)
    else
        try deal(ctx, options, selected.items, selected_tests, weights != null);

    // The fuzz targets the change reaches.
    var fuzz: std.ArrayList([]const u8) = .empty;
    var fuzz_total: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (options.engine) break;
        if (!std.mem.startsWith(u8, file.path, fuzz_targets_dir)) continue;
        if (std.mem.eql(u8, file.path, fuzz_targets_dir ++ "common.zig")) continue;
        fuzz_total += 1;
        if (distance[fi] != unreached) try fuzz.append(ctx.arena, file.path);
    }

    const words_of = struct {
        fn get(files: []const TestFile, file: u32) []const []const u8 {
            for (files) |tf| if (tf.file == file) return tf.words;
            return &.{};
        }
    }.get;
    const timed = weights != null;

    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("tier");
        try json.write(tier.label);
        try json.objectField("everything");
        try json.write(everything);
        try json.objectField("reason");
        try json.write(everything_reason orelse try std.fmt.allocPrint(ctx.arena, "{d} changed file{s} reach {d} of {d} test files", .{ changed.len, names.plural(changed.len), selected.items.len, test_files.items.len }));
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
            if (timed) {
                try json.objectField("seconds");
                try json.write(seconds(s.ns));
            }
            try json.objectField("filters");
            try json.beginArray();
            for (s.files.items) |fi| for (words_of(selected.items, fi)) |word| try json.write(word);
            try json.endArray();
            try json.endObject();
        }
        try json.endArray();
        if (options.budget_ns != null) {
            try json.objectField("left_out");
            try json.beginArray();
            for (left_out.items) |tf| try json.write(ctx.index.files[tf.file].path);
            try json.endArray();
        }
        try json.objectField("fuzz_targets");
        try json.write(fuzz.items);
        try json.objectField("fuzz_total");
        try json.write(fuzz_total);
        try json.endObject();
        try ctx.out.writeByte('\n');
    } else {
        const tests_text = try cli.thousands(ctx.arena, named_total);
        const where = if (options.engine) "only `test:all` holds" else "in core `test`";
        if (everything) {
            try ctx.out.print("plan: everything ({s}): {d} test files, {s} named tests {s}\n", .{ everything_reason.?, test_files.items.len, tests_text, where });
        } else {
            try ctx.out.print("plan: {d} changed file{s} reach {d} of {d} test files, {d} of {s} named tests {s}\n", .{ changed.len, names.plural(changed.len), selected.items.len, test_files.items.len, selected_tests, tests_text, where });
        }
        for (shards, 1..) |s, n| {
            try ctx.out.print("  shard {d}: {d} files, {d} tests", .{ n, s.files.items.len, s.tests });
            if (timed) try ctx.out.print(", {d} s", .{seconds(s.ns)});
            try ctx.out.writeByte(':');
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
        if (options.budget_ns != null and left_out.items.len > 0) {
            var tests: usize = 0;
            for (left_out.items) |tf| tests += tf.tests;
            try ctx.out.print("  left out: {d} test file{s}, {d} test{s}:", .{ left_out.items.len, names.plural(left_out.items.len), tests, names.plural(tests) });
            for (left_out.items[0..@min(left_out.items.len, 8)], 0..) |tf, at| {
                const dotted = try dottedPath(ctx, tier, tf.file);
                try ctx.out.print("{s} {s} ({d} s)", .{ if (at == 0) "" else ",", dotted, seconds(tf.ns) });
            }
            try ctx.out.writeAll(if (left_out.items.len > 8) " …\n" else "\n");
        }
        if (!options.engine) {
            try ctx.out.print("  fuzz: {d} of {d} targets", .{ fuzz.items.len, fuzz_total });
            for (fuzz.items[0..@min(fuzz.items.len, 8)]) |path| try ctx.out.print(" {s}", .{std.fs.path.basenamePosix(path)});
            try ctx.out.writeByte('\n');
        }
    }

    if (unfindable.items.len > 0) {
        try ctx.out.print("plan: {d} test file{s} a filtered build cannot find, so no shard would run {s}:\n", .{ unfindable.items.len, names.plural(unfindable.items.len), if (unfindable.items.len == 1) "it" else "them" });
        for (unfindable.items) |fi| try ctx.out.print("  {s}: {s}\n", .{ ctx.index.files[fi].path, try reach.chain(ctx.arena, ctx.index, fi) });
        try ctx.out.writeAll("  name each in a `test {}` block a root reaches (docs/TESTING.md -> \"A test file a filter cannot find\")\n");
        return 1;
    }
    return 0;
}

/// Seconds to the nearest one: what a line says and a shard's JSON holds.
fn seconds(ns: u64) u64 {
    return (ns + std.time.ns_per_s / 2) / std.time.ns_per_s;
}

/// The shards of the whole selection: the heaviest file first (the one with the
/// most tests without weights), into the shard with the least so far. As many
/// shards as hold `--shard-tests` tests each, up to `--shards`; none when no
/// test file is selected (an empty list of filters would run them all).
fn deal(ctx: cli.Context, options: Options, selected: []const TestFile, selected_tests: usize, by_time: bool) ![]Shard {
    const count = @min(options.shards, std.math.divCeil(usize, selected_tests, options.shard_tests) catch unreachable);
    const shards = try ctx.arena.alloc(Shard, count);
    for (shards) |*s| s.* = .{};
    const order = try ctx.arena.dupe(TestFile, selected);
    const Order = struct {
        ctx: cli.Context,
        by_time: bool,
        fn lessThan(o: @This(), a: TestFile, b: TestFile) bool {
            if (o.by_time and a.ns != b.ns) return a.ns > b.ns;
            if (a.tests != b.tests) return a.tests > b.tests;
            return std.mem.lessThan(u8, o.ctx.index.files[a.file].path, o.ctx.index.files[b.file].path);
        }
    };
    std.mem.sort(TestFile, order, Order{ .ctx = ctx, .by_time = by_time }, Order.lessThan);
    for (order) |tf| {
        var lightest: usize = 0;
        for (shards, 0..) |s, si| {
            const lighter = if (by_time) s.ns < shards[lightest].ns else s.tests < shards[lightest].tests;
            if (lighter) lightest = si;
        }
        shards[lightest].tests += tf.tests;
        shards[lightest].ns += tf.ns;
        try shards[lightest].files.append(ctx.arena, tf.file);
    }
    return shards;
}

/// The test files nearest the change that `--shards` shards of `--procs`
/// processes can run in `budget` nanoseconds each, in as few shards as hold as
/// much; the others go to `left_out`, the heaviest first. A file is one
/// process's, so one heavier than the budget is always left out.
fn fitBudget(ctx: cli.Context, options: Options, selected: []const TestFile, distance: []const u32, budget: u64, left_out: *std.ArrayList(TestFile)) ![]Shard {
    const order = try ctx.arena.dupe(TestFile, selected);
    const Nearest = struct {
        ctx: cli.Context,
        distance: []const u32,
        fn lessThan(o: @This(), a: TestFile, b: TestFile) bool {
            if (o.distance[a.file] != o.distance[b.file]) return o.distance[a.file] < o.distance[b.file];
            if (a.ns != b.ns) return a.ns < b.ns;
            return std.mem.lessThan(u8, o.ctx.index.files[a.file].path, o.ctx.index.files[b.file].path);
        }
    };
    std.mem.sort(TestFile, order, Nearest{ .ctx = ctx, .distance = distance }, Nearest.lessThan);

    var too_heavy: usize = 0;
    for (order) |tf| too_heavy += @intFromBool(tf.ns > budget);
    var count: usize = 1;
    const shards = while (true) : (count += 1) {
        const shards = try ctx.arena.alloc(Shard, count);
        for (shards) |*s| s.* = .{};
        const loads = try ctx.arena.alloc(u64, count * options.procs);
        @memset(loads, 0);
        left_out.clearRetainingCapacity();
        for (order) |tf| {
            const lightest = std.mem.findMin(u64, loads);
            if (loads[lightest] + tf.ns > budget) {
                try left_out.append(ctx.arena, tf);
                continue;
            }
            loads[lightest] += tf.ns;
            const shard = &shards[lightest / options.procs];
            shard.tests += tf.tests;
            shard.ns = @max(shard.ns, loads[lightest]);
            try shard.files.append(ctx.arena, tf.file);
        }
        if (left_out.items.len == too_heavy or count == options.shards) break shards;
    };
    std.mem.sort(TestFile, left_out.items, {}, struct {
        fn lessThan(_: void, a: TestFile, b: TestFile) bool {
            return a.ns > b.ns;
        }
    }.lessThan);
    var holding: usize = 0;
    for (shards) |s| holding += @intFromBool(s.files.items.len > 0);
    return shards[0..holding];
}

/// The weights file: lines of `<nanoseconds>\t<file>`, the file as the runner
/// names it (`editor.chrome_tests`), `#` before a comment. Null when it said
/// what is wrong with it.
fn readWeights(ctx: cli.Context, path: []const u8) !?std.StringHashMapUnmanaged(u64) {
    const bytes = ctx.source(path) orelse {
        try ctx.out.print("graph: cannot read the weights file {s}\n", .{path});
        return null;
    };
    var weights: std.StringHashMapUnmanaged(u64) = .empty;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse line.len;
        const ns = std.fmt.parseInt(u64, line[0..tab], 10) catch null;
        if (ns == null or tab + 1 >= line.len) {
            try ctx.out.print("graph: {s}: not `<nanoseconds><tab><file>`: {s}\n", .{ path, line });
            return null;
        }
        try weights.put(ctx.arena, line[tab + 1 ..], ns.?);
    }
    return weights;
}

/// `editor.chrome_tests`: the file as its tests' names begin, from the tier's
/// root folder, dots for slashes.
fn dottedPath(ctx: cli.Context, tier: reach_mod.Tier, file: u32) ![]const u8 {
    var rel = ctx.index.files[file].path;
    if (tier.dir.len > 0 and isUnder(rel, tier.dir)) rel = rel[tier.dir.len + 1 ..];
    const dotted = try ctx.arena.dupe(u8, rel[0 .. rel.len - ".zig".len]);
    std.mem.replaceScalar(u8, dotted, '/', '.');
    return dotted;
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

    const dotted = try dottedPath(ctx, tier, file);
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
