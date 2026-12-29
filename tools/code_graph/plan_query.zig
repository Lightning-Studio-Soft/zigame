//! `plan [--tier core|engine|all] [--shards N] [--shard-tests M] [--weights f]
//! [--budget S] [--procs P] [--also test file] [changed file …]`: what CI runs of a test tier, as
//! `-Dtest-filter` words split into shards of about the same number of tests,
//! or with a weights file of about the same time: as many as hold M tests each,
//! up to N (docs/TESTING.md -> "CI"). With no file, every test file the tier
//! compiles; given the files a change touches, the test files that import one
//! of them at any depth, and the fuzz targets that do. A path the graph cannot
//! follow (not Zig under src/, or not in the tree) asks for everything.
//!
//! `--tier engine` plans the test files that only the engine's binary holds
//! (`test:all`, which needs a GPU), not the core tier's, and `--tier all` every
//! file that binary holds. They take hours on a software GPU, so a check that
//! must answer in minutes gives a `--budget`: the seconds each of a shard's P
//! processes may run. The test files nearest the change go in first, the
//! cheapest first among equals, until no more fit: by the imports between them,
//! and one named like a changed file beside it (`chat_scroll_tests` for
//! `chat_pane`) is as near as one that imports it. A test file that takes its
//! tools from another test file is as near as that one, so a test file made
//! into several stays where it was. The rest are named as left
//! out, for the run that has the time. A test file that asks a type of a changed
//! file for its fields is as near as the change itself. One of the nearest goes in even where it
//! takes longer than there is time, and `-Dtest-seconds` ends it.
//!
//! `--also` names a test file that runs whatever the change is, before the
//! nearest ones. It is no change itself: nothing is near the change for being
//! named like it.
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
/// Reached by no import that the graph sees: it names a path of the source tree
/// it may read when it runs, or the change can reach anything. The farthest a
/// test file can be.
const farthest = unreached - 1;
/// How far the nearest test files are: the ones that import a changed file, read
/// it, or are of its family. (A changed test file is 0 away.)
const nearest = 1;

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

/// Which test files: the core tier's own, the ones only the engine's binary
/// holds, or all that binary holds.
const TierName = enum { core, engine, all };

const Options = struct {
    tier: TierName = .core,
    shards: usize = 4,
    shard_tests: usize = 1,
    weights: ?[]const u8 = null,
    budget_ns: ?u64 = null,
    procs: usize = 4,
    /// Test files to run whatever the change is.
    also: []const []const u8 = &.{},
    changed: []const []const u8 = &.{},

    /// Null when it said what is wrong with them.
    fn parse(ctx: cli.Context, args: []const []const u8) !?Options {
        var options: Options = .{};
        var changed: std.ArrayList([]const u8) = .empty;
        var also: std.ArrayList([]const u8) = .empty;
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
                if (std.meta.stringToEnum(TierName, value)) |name| {
                    options.tier = name;
                    continue;
                }
                try ctx.out.writeAll("graph: --tier needs core, engine or all\n");
                return null;
            }
            if (std.mem.eql(u8, flag, "--weights")) {
                options.weights = value;
                continue;
            }
            if (std.mem.eql(u8, flag, "--also")) {
                try also.append(ctx.arena, value);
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
        options.also = also.items;
        return options;
    }
};

pub fn plan(ctx: cli.Context, args: []const []const u8) !u8 {
    const options = try Options.parse(ctx, args) orelse return 2;
    const changed = options.changed;
    var weights: ?std.StringHashMapUnmanaged(u64) = null;
    if (options.weights) |path| weights = try readWeights(ctx, path) orelse return 2;

    const all_tiers = try reach_mod.tiers(ctx);
    const root_path = if (options.tier == .core) "src/core.zig" else "src/engine.zig";
    const tier = for (all_tiers) |t| {
        if (std.mem.eql(u8, ctx.index.files[t.root].path, root_path)) break t;
    } else {
        try ctx.out.print("graph: plan needs {s}, the tier's root\n", .{root_path});
        return 2;
    };
    const reach = try reach_mod.from(ctx.arena, ctx.index, tier.root, .all);
    const strong = try reach_mod.from(ctx.arena, ctx.index, tier.root, .strong);
    // The engine's binary holds the core tier's test files too, which `core` plans.
    const core: ?reach_mod.Reach = if (options.tier != .engine) null else for (all_tiers) |t| {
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
    // The files whose importers are still to follow, nearest first. A file only the
    // importer's tests use reaches those tests, and no farther: `spread` tells how
    // far away each file was when it was put in here.
    var queue: std.ArrayList(struct { file: u32, away: u32 }) = .empty;
    const spread = try ctx.arena.alloc(u32, ctx.index.files.len);
    @memset(spread, unreached);
    if (everything_reason == null) {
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
                if (everything_reason == null) everything_reason = try std.fmt.allocPrint(ctx.arena, "{s} is not Zig source under {s}/ that the graph follows{s}", .{ path, tier.dir, if (embeddable) ", nor a file one embeds" else "" });
                continue;
            }
            for (seeds) |fi| if (spread[fi] != 0) {
                spread[fi] = 0;
                distance[fi] = 0;
                try queue.append(ctx.arena, .{ .file = fi, .away = 0 });
            };
        }
        const importers = try reverseEdges(ctx);
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const at = queue.items[head];
            const tools = names.isTestFile(ctx.index.files[at.file].path);
            for (importers[at.file].items) |edge| {
                const shares = tools and at.away > 0 and names.isTestFile(ctx.index.files[edge.from].path);
                const away = if (shares) at.away else at.away + 1;
                distance[edge.from] = @min(distance[edge.from], away);
                if (edge.by_tests or spread[edge.from] <= away) continue;
                spread[edge.from] = away;
                try queue.append(ctx.arena, .{ .file = edge.from, .away = away });
            }
        }
        // A test that reads the source tree when it runs (a scan of every file
        // under src/) can fail on any change, imported or not.
        for (test_files.items) |tf| {
            const path = ctx.index.files[tf.file].path;
            if (distance[tf.file] != unreached and asksFields(ctx, path, changed)) distance[tf.file] = 0;
            const near = readsTree(ctx, tier.dir, path, changed) orelse continue;
            distance[tf.file] = @min(distance[tf.file], near);
        }
    }
    for (options.also) |path| {
        const held = for (test_files.items) |tf| {
            if (std.mem.eql(u8, ctx.index.files[tf.file].path, path)) break tf.file;
        } else {
            try ctx.out.print("graph: --also needs a test file of {s}: {s} is none\n", .{ tier.label, path });
            return 2;
        };
        distance[held] = 0;
    }
    const everything = everything_reason != null;
    // What the graph follows of such a change is still the nearest.
    if (everything) for (distance) |*away| {
        away.* = @min(away.*, farthest);
    };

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
    // One of a changed file's family that the change reaches tests what it changes.
    if (options.budget_ns != null) for (selected.items) |tf| {
        if (distance[tf.file] <= nearest or distance[tf.file] == farthest) continue;
        for (changed) |path| if (std.mem.eql(u8, familyOf(path), familyOf(ctx.index.files[tf.file].path))) {
            distance[tf.file] = nearest;
        };
    };
    const shards = if (options.budget_ns) |budget|
        try fitBudget(ctx, options, selected.items, distance, changed, budget, &left_out)
    else
        try deal(ctx, options, selected.items, selected_tests, weights != null);

    // The fuzz targets the change reaches.
    var fuzz: std.ArrayList([]const u8) = .empty;
    var fuzz_total: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (options.tier != .core) break;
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
    const also_text = if (options.also.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " and {d} always run", .{options.also.len});

    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("tier");
        try json.write(tier.label);
        try json.objectField("everything");
        try json.write(everything);
        try json.objectField("reason");
        try json.write(everything_reason orelse try std.fmt.allocPrint(ctx.arena, "{d} changed file{s}{s} reach {d} of {d} test files", .{ changed.len, names.plural(changed.len), also_text, selected.items.len, test_files.items.len }));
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
        const where = switch (options.tier) {
            .core => "in core `test`",
            .engine => "only `test:all` holds",
            .all => "in `test:all`",
        };
        if (everything) {
            try ctx.out.print("plan: everything ({s}): {d} test files, {s} named tests {s}\n", .{ everything_reason.?, test_files.items.len, tests_text, where });
        } else {
            try ctx.out.print("plan: {d} changed file{s}{s} reach {d} of {d} test files, {d} of {s} named tests {s}\n", .{ changed.len, names.plural(changed.len), also_text, selected.items.len, test_files.items.len, selected_tests, tests_text, where });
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
        if (options.tier == .core) {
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
/// much; the others go to `left_out`, the heaviest first. Those that run whatever
/// the change is (`--also`) come before all: a changed file nobody has timed
/// passes for quick, and may leave no time for what stands behind it. A file is one
/// process's. One of the nearest goes in wherever there is time left, and one
/// of short tests into a process with nothing else: it runs as far as there is
/// time for (`-Dtest-seconds`), and a test that has started is not stopped. A
/// changed file goes in when there is none left too: its new and changed tests
/// run before every file (`-Dtest-own`), and only a file that is in can.
fn fitBudget(ctx: cli.Context, options: Options, selected: []const TestFile, distance: []const u32, changed: []const []const u8, budget: u64, left_out: *std.ArrayList(TestFile)) ![]Shard {
    const order = try ctx.arena.dupe(TestFile, selected);
    const always = try ctx.arena.alloc(bool, ctx.index.files.len);
    @memset(always, false);
    for (options.also) |path| if (ctx.index.find(path)) |file| {
        always[file] = true;
    };
    const Nearest = struct {
        ctx: cli.Context,
        always: []const bool,
        distance: []const u32,
        fn lessThan(o: @This(), a: TestFile, b: TestFile) bool {
            if (o.always[a.file] != o.always[b.file]) return o.always[a.file];
            if (o.distance[a.file] != o.distance[b.file]) return o.distance[a.file] < o.distance[b.file];
            if (a.ns != b.ns) return a.ns < b.ns;
            return std.mem.lessThan(u8, o.ctx.index.files[a.file].path, o.ctx.index.files[b.file].path);
        }
    };
    std.mem.sort(TestFile, order, Nearest{ .ctx = ctx, .always = always, .distance = distance }, Nearest.lessThan);

    var count: usize = 1;
    const shards = while (true) : (count += 1) {
        const shards = try ctx.arena.alloc(Shard, count);
        for (shards) |*s| s.* = .{};
        const loads = try ctx.arena.alloc(u64, count * options.procs);
        @memset(loads, 0);
        left_out.clearRetainingCapacity();
        for (order) |tf| {
            const lightest = std.mem.findMin(u64, loads);
            const left = budget - loads[lightest];
            const short = tf.ns / @max(tf.tests, 1) <= budget / 8;
            const cut = (left == budget and short) or (left > 0 and distance[tf.file] <= nearest);
            const own = for (changed) |path| {
                if (std.mem.eql(u8, path, ctx.index.files[tf.file].path)) break true;
            } else false;
            if (tf.ns > left and !cut and !own) {
                try left_out.append(ctx.arena, tf);
                continue;
            }
            loads[lightest] += @min(tf.ns, left);
            const shard = &shards[lightest / options.procs];
            shard.tests += tf.tests;
            shard.ns = @max(shard.ns, loads[lightest]);
            try shard.files.append(ctx.arena, tf.file);
        }
        if (left_out.items.len == 0 or count == options.shards) break shards;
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

/// A file that imports another.
const Importer = struct {
    from: u32,
    /// Only its named tests use what it imports, so a change there reaches them
    /// and none of the files that import this one.
    by_tests: bool,
};

/// Per file, the files that import it: each `@import` of a path, and of a
/// module build.zig makes from one of our files. The import that names a test
/// file in a `test {}` block is none: it only puts that file in the binary.
fn reverseEdges(ctx: cli.Context) ![]std.ArrayList(Importer) {
    const edges = try ctx.arena.alloc(std.ArrayList(Importer), ctx.index.files.len);
    for (edges) |*e| e.* = .empty;
    const mods = try build_modules.list(ctx);
    for (ctx.index.files, 0..) |file, fi| {
        for (file.outline.imports, file.targets) |import, target| {
            if (import.context == .unnamed_test) continue;
            const edge: Importer = .{
                .from = @intCast(fi),
                .by_tests = import.context == .named_test or (import.context == .decl and !import.used),
            };
            if (target != none) {
                try edges[target].append(ctx.arena, edge);
                continue;
            }
            for (mods) |m| {
                if (!std.mem.eql(u8, import.path, m.name)) continue;
                const to = ctx.index.find(m.path) orelse continue;
                try edges[to].append(ctx.arena, edge);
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

/// How far from the change a test file is that names `dir` or a path under it in
/// a string, so opens the source tree when it runs (`openDir(io, "src", …)`),
/// which an import graph cannot see: as near as an importer when it names a
/// changed file or a folder one is in, as it reads that file itself, else the
/// farthest. Null when it names none.
fn readsTree(ctx: cli.Context, dir: []const u8, path: []const u8, changed: []const []const u8) ?u32 {
    const text = ctx.source(path) orelse return null;
    var found: ?u32 = null;
    var rest: []const u8 = text;
    while (std.mem.indexOfScalar(u8, rest, '"')) |at| {
        rest = rest[at + 1 ..];
        if (!std.mem.startsWith(u8, rest, dir)) continue;
        const named = std.mem.trimEnd(u8, rest[0 .. std.mem.indexOfAny(u8, rest, "\"\n") orelse rest.len], "/");
        if (named.len > dir.len and named[dir.len] != '/') continue;
        for (changed) |file| if (std.mem.eql(u8, file, named) or isUnder(file, named)) return nearest;
        found = farthest;
    }
    return found;
}

/// Whether a test file asks a type that a changed file declares for its fields
/// (`std.meta.fieldNames(gltf.Primitive)`): it holds a list of its own against them, and one
/// field more breaks it. A budget goes first to what is as near as this, and a file that much
/// else imports has more importers than there is time for. By the type's name alone, so not
/// for a type of the test file's own: many files have a `Step`.
fn asksFields(ctx: cli.Context, path: []const u8, changed: []const []const u8) bool {
    const text = ctx.source(path) orelse return false;
    const own = ctx.index.files[ctx.index.find(path) orelse return false].outline.decls;
    for ([_][]const u8{ "fieldNames(", "meta.fields(", "FieldEnum(", "@typeInfo(" }) |call| {
        var rest: []const u8 = text;
        while (std.mem.indexOf(u8, rest, call)) |at| {
            rest = rest[at + call.len ..];
            var end: usize = 0;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_' or rest[end] == '.')) end += 1;
            const chain = rest[0..end];
            const name = chain[if (std.mem.lastIndexOfScalar(u8, chain, '.')) |dot| dot + 1 else 0..];
            // `T` is a type the test's own function is handed.
            if (name.len < 2 or (name.len == chain.len and declares(own, name))) continue;
            for (changed) |file| {
                if (declares(ctx.index.files[ctx.index.find(file) orelse continue].outline.decls, name)) return true;
            }
        }
    }
    return false;
}

/// Whether one of them is a type of that name with fields or tags, not another name for one.
fn declares(decls: []const extract.Decl, name: []const u8) bool {
    return for (decls) |decl| {
        if (decl.has_members and std.mem.eql(u8, decl.name, name)) break true;
    } else false;
}

/// A file's folder and the first word of its name: `src/editor/chat` for
/// src/editor/chat_pane.zig and src/editor/chat_scroll_tests.zig.
fn familyOf(path: []const u8) []const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    return path[0 .. std.mem.indexOfAnyPos(u8, path, name, "_.") orelse path.len];
}

fn isUnder(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}
