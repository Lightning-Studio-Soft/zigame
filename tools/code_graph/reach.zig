//! Which files a root reaches through `@import`, and which of those every
//! filtered test run compiles (`extract.zig` says which imports are strong).
//! The roots: the three layers (`core.zig`, `scene_mod.zig`, `engine.zig`)
//! and the test binaries `build.zig` names.
const std = @import("std");
const cli = @import("cli.zig");
const index_mod = @import("index.zig");
const extract = @import("extract.zig");
const Allocator = std.mem.Allocator;
const none = extract.none;

pub const Reach = struct {
    /// Per file: the file it was first reached from, `none` for the root
    /// and for a file not reached.
    from: []u32,
    /// The import in `from` that reached it.
    via: []u32,
    reached: []bool,

    pub fn has(reach: Reach, file: u32) bool {
        return reach.reached[file];
    }

    /// root → … → file, as paths.
    pub fn chain(reach: Reach, arena: Allocator, index: *const index_mod.Index, file: u32) ![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        var at = file;
        var guard: usize = 0;
        while (at != none and guard < 64) : (guard += 1) {
            try parts.insert(arena, 0, index.files[at].path);
            at = reach.from[at];
        }
        return std.mem.join(arena, " → ", parts.items);
    }
};

/// Breadth first from `root`: every import edge, or (`strong_only`) the ones
/// a filtered test build analyses for sure.
pub const Mode = enum {
    /// Every import edge: what the unfiltered build compiles.
    all,
    /// The edges a filtered build analyses for sure: imports in unnamed tests
    /// and comptime blocks, and the decls those blocks name.
    strong,
    /// The edges a filtered build analyses in practice: every one but those
    /// inside named tests and decl imports named only there (`Import.used`).
    /// The unnamed blocks of the files it reaches are what a filtered run runs.
    filtered,
};

pub fn from(arena: Allocator, index: *const index_mod.Index, root: u32, mode: Mode) !Reach {
    const strong_only = mode == .strong;
    const n = index.files.len;
    const reach: Reach = .{
        .from = try arena.alloc(u32, n),
        .via = try arena.alloc(u32, n),
        .reached = try arena.alloc(bool, n),
    };
    @memset(reach.from, none);
    @memset(reach.via, none);
    @memset(reach.reached, false);
    // 2 = reached with every pub decl referenced (`refAllDecls` on it).
    const state = try arena.alloc(u8, n);
    @memset(state, 0);
    var queue: std.ArrayList(u32) = .empty;
    try queue.append(arena, root);
    state[root] = 1;
    reach.reached[root] = true;
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const at = queue.items[head];
        const file = index.files[at];
        for (file.outline.imports, 0..) |import, j| {
            const target = file.targets[j];
            if (target == none) continue;
            if (mode == .filtered and !import.used and !import.strong) continue;
            if (strong_only and !import.strong) {
                // A pub file-level import, when this file's pub decls are all referenced.
                if (state[at] != 2 or import.context != .decl or import.owner == none) continue;
                const owner = file.outline.decls[import.owner];
                if (!owner.is_pub or owner.parent != none) continue;
            }
            const next_state: u8 = if (strong_only and import.all_pub) 2 else 1;
            if (state[target] >= next_state) continue;
            if (!reach.reached[target]) {
                reach.reached[target] = true;
                reach.from[target] = at;
                reach.via[target] = @intCast(j);
            }
            state[target] = next_state;
            try queue.append(arena, target);
        }
    }
    return reach;
}

pub const Tier = struct {
    root: u32,
    /// How a person runs it: "core `test`", "`test:all`".
    label: []const u8,
    /// Test names are qualified from this directory (`ops.tick_ops_tests.test.…`).
    dir: []const u8,
};

/// The test binaries, narrowest first: the core tier, the whole engine, the
/// browser's core tests, then each release tool's own root named in build.zig.
pub fn tiers(ctx: cli.Context) ![]Tier {
    var list: std.ArrayList(Tier) = .empty;
    const fixed = [_][2][]const u8{
        .{ "src/core.zig", "core `test`" },
        .{ "src/engine.zig", "`test:all`" },
        .{ "src/core_wasi_tests.zig", "`web-test`" },
    };
    for (fixed) |entry| {
        const root = ctx.index.find(entry[0]) orelse continue;
        try list.append(ctx.arena, .{ .root = root, .label = entry[1], .dir = std.fs.path.dirnamePosix(entry[0]) orelse "" });
    }
    // `b.path("tools/…_tests.zig")` in build.zig: a tool's own test binary,
    // run by `test:tools` (and `test`).
    if (ctx.source("build.zig")) |build| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, build, at, "b.path(\"tools/")) |start| {
            const open = start + "b.path(\"".len;
            const close = std.mem.indexOfScalarPos(u8, build, open, '"') orelse break;
            at = close;
            const path = build[open..close];
            if (!std.mem.endsWith(u8, path, "_tests.zig")) continue;
            const root = ctx.index.find(path) orelse continue;
            try list.append(ctx.arena, .{ .root = root, .label = "`test:tools`", .dir = std.fs.path.dirnamePosix(path) orelse "" });
        }
    }
    return list.toOwnedSlice(ctx.arena);
}

/// The narrowest tier whose root reaches `file`, with that reach.
pub fn tierOf(ctx: cli.Context, all: []const Tier, file: u32) !?struct { tier: Tier, reach: Reach } {
    for (all) |tier| {
        const reach = try from(ctx.arena, ctx.index, tier.root, .all);
        if (reach.has(file)) return .{ .tier = tier, .reach = reach };
    }
    return null;
}

/// `ops.tick_ops_tests.test.tick: a zero step`: what `-Dtest-filter` is
/// matched against (measured with the pinned Zig: the file's path from the
/// root module's directory, dots for slashes).
pub fn qualifiedTestName(arena: Allocator, dir: []const u8, path: []const u8, decl: extract.Decl) ![]const u8 {
    var rel = path;
    if (dir.len > 0 and std.mem.startsWith(u8, rel, dir) and rel.len > dir.len and rel[dir.len] == '/') rel = rel[dir.len + 1 ..];
    rel = rel[0 .. rel.len - ".zig".len];
    const dotted = try arena.dupe(u8, rel);
    std.mem.replaceScalar(u8, dotted, '/', '.');
    const kind = if (decl.kind == .decltest) "decltest" else "test";
    return std.fmt.allocPrint(arena, "{s}.{s}.{s}", .{ dotted, kind, decl.name });
}

/// How many named tests under `dir` a filter word matches, and how many of
/// them are in `file`.
pub fn filterCount(ctx: cli.Context, dir: []const u8, word: []const u8, file: ?u32) !struct { total: usize, here: usize } {
    var total: usize = 0;
    var here: usize = 0;
    for (ctx.index.files, 0..) |f, fi| {
        if (dir.len > 0 and !(std.mem.startsWith(u8, f.path, dir) and f.path.len > dir.len and f.path[dir.len] == '/')) continue;
        for (f.outline.decls) |decl| {
            if (decl.kind != .test_named and decl.kind != .decltest) continue;
            const name = try qualifiedTestName(ctx.arena, dir, f.path, decl);
            if (std.mem.indexOf(u8, name, word) == null) continue;
            total += 1;
            if (file != null and file.? == fi) here += 1;
        }
    }
    return .{ .total = total, .here = here };
}

/// The unnamed `test {}` blocks a filtered run of `root` runs whatever the
/// filter, and which count in its "N passed": at least those of the files
/// reached for sure (`.strong`), at most those reached in practice
/// (`.filtered`). Which lazily referenced files the compiler analyses lies
/// between, and only analysis knows (measured on the real tree, core `test`
/// filtered to `ws_live_tests`: 410 unnamed blocks ran; the range said 370–415).
pub fn unnamedUnderFilter(ctx: cli.Context, root: u32) !struct { low: usize, high: usize } {
    return .{ .low = try unnamedReached(ctx, root, .strong), .high = try unnamedReached(ctx, root, .filtered) };
}

fn unnamedReached(ctx: cli.Context, root: u32, mode: Mode) !usize {
    const reach = try from(ctx.arena, ctx.index, root, mode);
    var count: usize = 0;
    for (ctx.index.files, 0..) |file, fi| {
        if (!reach.reached[fi]) continue;
        for (file.outline.decls) |decl| count += @intFromBool(decl.kind == .test_unnamed);
    }
    return count;
}
