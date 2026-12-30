//! Which of a test binary's tests one shard runs (docs/TESTING.md -> "Shards").
//!
//! `zig build test -Dtest-jobs=N` runs N processes of the same test binary at
//! once, each given `--shard=i/N`. Every process works out the same split from
//! the same inputs (the binary's test names and the optional weights file), so
//! each test runs in exactly one shard and a shard the build runner restarts
//! after a crash picks the same tests again.
//!
//! The split deals out whole files, never single tests: the tests of one file
//! often share what the first of them makes in a process (a gate's steps read
//! one run of it), and dealt one by one every shard made it again. A file the
//! weights file names (or names tests of: the slowest ones, measured) weighs
//! its line (or their sum); those files are dealt out first, heaviest first,
//! each to the shard with the least weight so far; every other file goes
//! round-robin by its place in the binary. With no weights it is plain
//! round-robin, by file.
//!
//! A run that may end before its last test (`-Dtest-seconds`) says which come
//! first: a list of words, the nearest to a change first. The files are then
//! dealt out in the order of the first word their tests' names hold, each to
//! the shard with the least weight so far, and a shard runs its own in that
//! order, so what it has no time for is what is farthest from the change. Before
//! all files come the tests that are the change's own, new or changed ones: each
//! by itself, as a slow one above it in its file would leave it no time.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Shard `number` of `count`, counted from 1.
pub const Shard = struct {
    number: u32,
    count: u32,

    /// The whole binary in one process: what an unsharded run is.
    pub const whole: Shard = .{ .number = 1, .count = 1 };

    /// Reads `i/n` with 1 <= i <= n.
    pub fn parse(text: []const u8) error{InvalidShard}!Shard {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
        const number = std.fmt.parseUnsigned(u32, text[0..slash], 10) catch return error.InvalidShard;
        const count = std.fmt.parseUnsigned(u32, text[slash + 1 ..], 10) catch return error.InvalidShard;
        if (count == 0 or number == 0 or number > count) return error.InvalidShard;
        return .{ .number = number, .count = count };
    }
};

/// Whether shard `number` (from 1) is one `part` runs: `-Dtest-part=i/n` splits
/// a binary's `-Dtest-jobs` shards between n machines (CI's GPU jobs), and part
/// i runs shards i, i + n, i + 2n, ... The heaviest files are dealt out first
/// across all the shards, so each part gets its share of them.
pub fn inPart(part: Shard, number: u32) bool {
    return (number - 1) % part.count == part.number - 1;
}

/// How long the slowest tests take: lines of `<nanoseconds>\t<name>`, where a
/// name is a test's, as a run with `-Dtest-times` writes them, or a whole
/// file's (`fileOf`), which stands for all its tests. Blank lines and lines
/// starting with `#` are skipped; a name given twice keeps its larger time.
pub const Weights = struct {
    map: std.StringHashMapUnmanaged(u64) = .empty,

    /// Parses `bytes`, which must outlive the result (names point into it).
    pub fn parse(gpa: Allocator, bytes: []const u8) (Allocator.Error || error{InvalidWeights})!Weights {
        var weights: Weights = .{};
        errdefer weights.deinit(gpa);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or line[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidWeights;
            const nanoseconds = std.fmt.parseUnsigned(u64, line[0..tab], 10) catch return error.InvalidWeights;
            const name = line[tab + 1 ..];
            if (name.len == 0) return error.InvalidWeights;
            const entry = try weights.map.getOrPut(gpa, name);
            if (!entry.found_existing or entry.value_ptr.* < nanoseconds) entry.value_ptr.* = nanoseconds;
        }
        return weights;
    }

    pub fn deinit(weights: *Weights, gpa: Allocator) void {
        weights.map.deinit(gpa);
    }
};

/// What a file no line of the weights names counts for each of its tests when
/// the files are dealt by a list of words: the weights keep every file that
/// takes a tenth of a second or more.
pub const unweighed_test_ns = 20 * std.time.ns_per_ms;

/// What runs before the rest.
pub const Order = struct {
    /// Whole names of tests, each dealt by itself, before every file.
    own: []const []const u8 = &.{},
    /// Words, from the nearest on: a file comes where the first one that its
    /// tests' names hold stands, and one that holds none comes last.
    first: []const []const u8 = &.{},
};

/// The indexes into `names` that `shard` runs, in the order it runs them: the
/// binary's, or `order`'s. Caller frees.
pub fn select(gpa: Allocator, names: []const []const u8, shard: Shard, weights: ?*const Weights, order: Order) Allocator.Error![]u32 {
    std.debug.assert(shard.number >= 1 and shard.number <= shard.count);
    const ours = shard.number - 1;

    var own: std.StringHashMapUnmanaged(u32) = .empty;
    defer own.deinit(gpa);
    for (order.own, 0..) |name, at| {
        const seen = try own.getOrPut(gpa, name);
        if (!seen.found_existing) seen.value_ptr.* = @intCast(at);
    }

    // Each test's file, numbered in the order the binary first names it. One of
    // `own` is a file of its own.
    const file_of = try gpa.alloc(u32, names.len);
    defer gpa.free(file_of);
    var numbers: std.StringHashMapUnmanaged(u32) = .empty;
    defer numbers.deinit(gpa);
    for (names, 0..) |name, index| {
        const seen = try numbers.getOrPut(gpa, if (own.contains(name)) name else fileOf(name));
        if (!seen.found_existing) seen.value_ptr.* = numbers.count() - 1;
        file_of[index] = seen.value_ptr.*;
    }
    const file_count = numbers.count();

    // A file weighs its own line in the weights file, else what the lines of
    // its tests add up to.
    const file_ns = try gpa.alloc(u64, file_count);
    defer gpa.free(file_ns);
    @memset(file_ns, 0);
    const weighed_file = try gpa.alloc(bool, file_count);
    defer gpa.free(weighed_file);
    @memset(weighed_file, false);
    if (weights) |list| {
        for (names, file_of) |name, file| {
            if (list.map.get(name)) |ns| {
                file_ns[file] += ns;
                weighed_file[file] = true;
            }
        }
        var files = numbers.iterator();
        while (files.next()) |entry| {
            if (list.map.get(entry.key_ptr.*)) |ns| {
                file_ns[entry.value_ptr.*] = ns;
                weighed_file[entry.value_ptr.*] = true;
            }
        }
    }

    const owner = try gpa.alloc(u32, file_count);
    defer gpa.free(owner);
    const loads = try gpa.alloc(u64, shard.count);
    defer gpa.free(loads);
    @memset(loads, 0);

    if (order.own.len + order.first.len > 0) {
        // Each file's place among the words, which come after `own`, and the
        // files in that order (the binary's among equals).
        const words_from: u32 = @intCast(order.own.len);
        const place = try gpa.alloc(u32, file_count);
        defer gpa.free(place);
        @memset(place, @intCast(order.own.len + order.first.len));
        const tests = try gpa.alloc(u32, file_count);
        defer gpa.free(tests);
        @memset(tests, 0);
        for (names, file_of) |name, file| {
            tests[file] += 1;
            if (own.get(name)) |at| {
                place[file] = at;
                continue;
            }
            for (order.first[0 .. place[file] - words_from], words_from..) |word, at| if (std.mem.indexOf(u8, name, word) != null) {
                place[file] = @intCast(at);
                break;
            };
        }
        const by_place = try gpa.alloc(u32, file_count);
        defer gpa.free(by_place);
        for (by_place, 0..) |*file, at| file.* = @intCast(at);
        const Nearest = struct {
            place: []const u32,
            file_of: []const u32,
            fn file(by: @This(), left: u32, right: u32) bool {
                return by.place[left] < by.place[right];
            }
            fn of(by: @This(), left: u32, right: u32) bool {
                return by.file(by.file_of[left], by.file_of[right]);
            }
        };
        const nearest: Nearest = .{ .place = place, .file_of = file_of };
        std.mem.sort(u32, by_place, nearest, Nearest.file);
        for (by_place) |file| {
            const lightest = lightestOf(loads);
            loads[lightest] += if (weighed_file[file]) file_ns[file] else @as(u64, tests[file]) * unweighed_test_ns;
            owner[file] = lightest;
        }
        const picked = try ownedBy(gpa, file_of, owner, ours);
        std.mem.sort(u32, picked, nearest, Nearest.of);
        return picked;
    }

    var weighed: std.ArrayList(u32) = .empty;
    defer weighed.deinit(gpa);
    var unweighed_count: u32 = 0;
    for (0..file_count) |file| {
        if (weighed_file[file]) {
            try weighed.append(gpa, @intCast(file));
        } else {
            owner[file] = unweighed_count % shard.count;
            unweighed_count += 1;
        }
    }

    // The weighed files, heaviest first (ties in the binary's order), each to
    // the shard with the least weighed time so far (the lowest number on a
    // tie).
    const Heaviest = struct {
        file_ns: []const u64,
        fn first(by: @This(), left: u32, right: u32) bool {
            if (by.file_ns[left] != by.file_ns[right]) return by.file_ns[left] > by.file_ns[right];
            return left < right;
        }
    };
    std.mem.sort(u32, weighed.items, Heaviest{ .file_ns = file_ns }, Heaviest.first);
    for (weighed.items) |file| {
        const lightest = lightestOf(loads);
        loads[lightest] += file_ns[file];
        owner[file] = lightest;
    }
    return ownedBy(gpa, file_of, owner, ours);
}

/// The shard with the least so far, the lowest number on a tie.
fn lightestOf(loads: []const u64) u32 {
    return @intCast(std.mem.findMin(u64, loads));
}

/// The tests of the files `ours` owns, in the binary's order. Caller frees.
fn ownedBy(gpa: Allocator, file_of: []const u32, owner: []const u32, ours: u32) Allocator.Error![]u32 {
    var picked: std.ArrayList(u32) = .empty;
    errdefer picked.deinit(gpa);
    for (file_of, 0..) |file, index| {
        if (owner[file] == ours) try picked.append(gpa, @intCast(index));
    }
    return picked.toOwnedSlice(gpa);
}

/// The file a test is in: its name up to `.test.` (`.decltest.` for a
/// doctest), as Zig names a test `<namespace>.test.<its words>`. A name with
/// neither (an unnamed `test {}` block) is a file of its own.
pub fn fileOf(name: []const u8) []const u8 {
    for ([_][]const u8{ ".test.", ".decltest." }) |marker| {
        if (std.mem.indexOf(u8, name, marker)) |end| return name[0..end];
    }
    return name;
}

/// Whether `name` is a test's that somebody gave words, and no unnamed `test {}` block's.
pub fn isNamed(name: []const u8) bool {
    return fileOf(name).len < name.len;
}
