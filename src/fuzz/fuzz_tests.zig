//! **The fuzz tests** (docs/TESTING.md -> "Fuzzing"). For every target in
//! `targets.zig` two tests:
//!
//! - **corpus mode** — the seeds in `tests/fuzz/<target>/` as they are, then
//!   `ZIGAME_FUZZ_ITERATIONS` deterministic variants (default 200) from
//!   `ZIGAME_FUZZ_SEED` (default below). This is what `zig build test` runs on
//!   every build and CI runs longer with a fresh seed.
//! - **coverage-guided** — the same target through `std.testing.fuzz`. In a
//!   plain run it replays the seeds once; under `zig build fuzz --fuzz=<n>`
//!   (64-bit Linux on this Zig pin) the fuzzer drives it.
//!
//! Plus the harness's own checks: that it catches each kind of finding, that
//! the corpus on disk and `corpus.zig` agree, and that every seed reaches the
//! parser's far side (a seed refused on its first byte explores nothing).
const std = @import("std");
const fuzz = @import("fuzz.zig");
const targets = @import("targets.zig");
const corpus = @import("fuzz_corpus");
const fuzz_paths = @import("fuzz_paths");
const png = @import("../image/png.zig");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;

/// Variants per target in a plain `zig build test`.
const default_iterations: usize = 200;
/// Where a plain run starts. CI's `zig build fuzz` passes its own.
const default_seed: u64 = 0x2160_F022;

/// What the environment asks of a corpus run.
const Settings = struct {
    iterations: usize = default_iterations,
    seed: u64 = default_seed,
    /// Run only these targets (`ZIGAME_FUZZ_ONLY`: names separated by spaces or
    /// commas), in both modes.
    only: ?[]const u8 = null,
    /// `ZIGAME_FUZZ_INPUT`: corpus mode runs this one file through the target and
    /// nothing else (how a coverage-guided finding is run again).
    input_path: ?[]const u8 = null,
    /// `ZIGAME_FUZZ_CURRENT`: each input is written here before it runs.
    current_path: ?[]const u8 = null,
    /// `ZIGAME_FUZZ_REPRO`: run only this iteration (and write it out).
    repro_iteration: ?usize = null,
    /// Print a line per target (set whenever the environment chose anything).
    verbose: bool = false,

    fn deinit(self: Settings) void {
        if (self.only) |text| allocator.free(text);
        if (self.current_path) |text| allocator.free(text);
        if (self.input_path) |text| allocator.free(text);
    }

    /// Whether `ZIGAME_FUZZ_ONLY` leaves this target in (every target, unset).
    fn picks(self: Settings, name: []const u8) bool {
        const only = self.only orelse return true;
        var names = std.mem.tokenizeAny(u8, only, " ,\t\r\n");
        while (names.next()) |listed| {
            if (std.mem.eql(u8, listed, name)) return true;
        }
        return false;
    }
};

fn environment(name: []const u8) ?[]u8 {
    return std.testing.environ.getAlloc(allocator, name) catch null;
}

fn readSettings() Settings {
    var settings = Settings{};
    if (environment("ZIGAME_FUZZ_ITERATIONS")) |text| {
        defer allocator.free(text);
        settings.iterations = std.fmt.parseInt(usize, std.mem.trim(u8, text, " \r\n"), 0) catch default_iterations;
        settings.verbose = true;
    }
    if (environment("ZIGAME_FUZZ_SEED")) |text| {
        defer allocator.free(text);
        settings.seed = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 0) catch default_seed;
        settings.verbose = true;
    }
    if (environment("ZIGAME_FUZZ_REPRO")) |text| {
        defer allocator.free(text);
        settings.repro_iteration = std.fmt.parseInt(usize, std.mem.trim(u8, text, " \r\n"), 0) catch null;
        settings.verbose = true;
    }
    settings.only = environment("ZIGAME_FUZZ_ONLY");
    settings.current_path = environment("ZIGAME_FUZZ_CURRENT");
    settings.input_path = environment("ZIGAME_FUZZ_INPUT");
    return settings;
}

fn limits() fuzz.Limits {
    return .{ .io = std.testing.io };
}

/// `tests/fuzz/<target>/` as the harness's seed type, built at compile time.
fn seedsOf(comptime name: []const u8) []const fuzz.Seed {
    const converted = comptime blk: {
        const source = corpus.seedsOf(name);
        var out: [source.len]fuzz.Seed = undefined;
        for (source, 0..) |seed, index| out[index] = .{ .name = seed.name, .bytes = seed.bytes };
        const final = out;
        break :blk final;
    };
    return &converted;
}

/// Parsers log what they refuse (a warning per bad field), which is the point
/// in a project and thousands of lines here: the fuzz tests print only what
/// they find. The test runner puts the level back before the next test.
fn quietLogs() void {
    std.testing.log_level = .err;
}

/// The corpus-mode test body for one target.
fn corpusMode(comptime name: []const u8) !void {
    const settings = readSettings();
    defer settings.deinit();
    try corpusWith(settings, name);
}

fn corpusWith(settings: Settings, comptime name: []const u8) !void {
    quietLogs();
    const target = targets.byName(name) orelse return error.UnknownTarget;
    if (!settings.picks(name)) return error.SkipZigTest;
    if (settings.input_path) |path| return replayFile(target, std.Io.Dir.cwd(), path);
    const summary = try fuzz.runCorpus(target, allocator, seedsOf(name), .{
        .iterations = settings.iterations,
        .seed = settings.seed,
        .limits = limits(),
        .current_path = settings.current_path,
        .repro_iteration = settings.repro_iteration,
    });
    if (settings.verbose) {
        std.debug.print("fuzz: {s}: {d} cases ({d} accepted, {d} refused), seed 0x{x}; the most one case held {d} KiB, the slowest took {d} ms of CPU\n", .{ name, summary.cases, summary.accepted, summary.refused, settings.seed, summary.peak_bytes / 1024, summary.slowest_ms });
    }
}

/// `ZIGAME_FUZZ_INPUT`: one file through the target, nothing else. A finding is
/// reported as any other; anything else prints its verdict, so a fix shows.
fn replayFile(target: *const fuzz.Target, dir: std.Io.Dir, path: []const u8) !void {
    const bytes = try dir.readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(bytes);
    // Either run may have found it, each with what it does.
    const both = [_]fuzz.Target{ target.*, target.forGuided() };
    for (both[0..if (target.run_guided == null) 1 else 2]) |*as_run| {
        const measured = fuzz.runMeasured(as_run, allocator, bytes, limits());
        if (measured.verdict.failed()) {
            fuzz.report(.{ .target = target.name, .guided = true }, measured.verdict, bytes);
            return error.FuzzFindings;
        }
        const outcome = switch (measured.verdict) {
            .refused => |err| @errorName(err),
            else => "accepted",
        };
        std.debug.print("fuzz: {s}: {s} ({d} bytes) is not a finding: {s} in {d} ms\n", .{ target.name, path, bytes.len, outcome, measured.elapsed_ms });
    }
}

/// The coverage-guided test body for one target.
fn coverageGuided(comptime name: []const u8) !void {
    const settings = readSettings();
    defer settings.deinit();
    try guidedWith(settings, name);
}

/// `ZIGAME_FUZZ_ONLY` picks the targets here too: CI fuzzes them a few at a time,
/// each group with its own `--fuzz` budget, from one instrumented binary.
fn guidedWith(settings: Settings, comptime name: []const u8) !void {
    quietLogs();
    const target = targets.byName(name) orelse return error.UnknownTarget;
    if (!settings.picks(name)) return error.SkipZigTest;
    const seeds = try fuzz.smithCorpus(allocator, seedsOf(name));
    defer fuzz.freeSmithCorpus(allocator, seeds);
    try std.testing.fuzz(fuzz.SmithContext{ .target = target, .limits = limits(), .parent = std.testing.allocator }, fuzz.smithOne, .{ .corpus = seeds });
}

// ─── The corpus and the targets agree ──────────────────────────────────────

test "fuzz: every target has its two tests in this file" {
    const source = @embedFile("fuzz_tests.zig");
    for (targets.all) |target| {
        for ([_][]const u8{ "corpusMode", "coverageGuided" }) |mode| {
            var buffer: [96]u8 = undefined;
            const call = try std.fmt.bufPrint(&buffer, "{s}(\"{s}\")", .{ mode, target.name });
            errdefer std.debug.print("fuzz: nothing here runs {s}\n", .{call});
            try std.testing.expect(std.mem.indexOf(u8, source, call) != null);
        }
    }
}

test "fuzz: every target has a corpus folder, and every file on disk is in corpus.zig" {
    for (targets.all) |target| {
        try std.testing.expect(corpus.seedsOf(target.name).len > 0);
    }
    for (corpus.folders) |folder| {
        if (targets.byName(folder.target) == null) {
            std.debug.print("tests/fuzz/{s}/ is a folder no target reads\n", .{folder.target});
            return error.TestUnexpectedResult;
        }
    }
    // Walk the folders on disk: a file dropped in but not listed never runs.
    const root = std.fs.path.dirname(fuzz_paths.corpus_file) orelse return error.TestUnexpectedResult;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var missing: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const folder = std.fs.path.dirname(entry.path) orelse continue;
        const listed = for (corpus.seedsOf(folder)) |seed| {
            if (std.mem.eql(u8, seed.name, entry.basename)) break true;
        } else false;
        if (!listed) {
            std.debug.print("tests/fuzz/{s} is on disk but not in tests/fuzz/corpus.zig\n", .{entry.path});
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "fuzz: every seed reaches the parser's far side (refused- seeds excepted)" {
    quietLogs();
    var wrong: usize = 0;
    for (targets.all) |target| {
        for (corpus.seedsOf(target.name)) |seed| {
            const verdict = fuzz.runOne(target, allocator, seed.bytes, limits());
            const expect_refusal = std.mem.startsWith(u8, seed.name, "refused-");
            const is_repro = std.mem.startsWith(u8, seed.name, "repro-");
            const ok = switch (verdict) {
                .accepted => !expect_refusal,
                .refused => expect_refusal or is_repro,
                else => false,
            };
            if (!ok) {
                wrong += 1;
                fuzz.report(.{ .target = target.name, .seed_name = seed.name }, verdict, seed.bytes);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "fuzz: every target takes an input as long as the coverage-guided fuzzer makes one" {
    quietLogs();
    const input = try allocator.alloc(u8, fuzz.max_smith_input);
    defer allocator.free(input);
    var random: std.Random.DefaultPrng = .init(default_seed);
    random.random().bytes(input);
    var wrong: usize = 0;
    for (targets.all) |target| {
        const verdict = fuzz.runOne(target, allocator, input, limits());
        if (!verdict.failed()) continue;
        wrong += 1;
        fuzz.report(.{ .target = target.name, .guided = true }, verdict, input);
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

// ─── What the coverage-guided run plays ────────────────────────────────────

fn navLevelSeed(name: []const u8) ![]const u8 {
    for (corpus.seedsOf("nav_level")) |seed| {
        if (std.mem.eql(u8, seed.name, name)) return seed.bytes;
    }
    return error.UnknownSeed;
}

test "fuzz: nav_level gives the coverage-guided run a tenth of a large level's ground" {
    quietLogs();
    const nav_level = targets.nav_level;
    // A level with more tiles than are built, played on three threads as well.
    const wide = try navLevelSeed("numbers-nobody-means.bin");
    const ordinary = try nav_level.playAt(&nav_level.ordinary, allocator, wide);
    const guided = try nav_level.playAt(&nav_level.guided, allocator, wide);
    // Counted, not timed: the most pieces that such a play can be made of.
    try std.testing.expect(guided.tiles > 0);
    try std.testing.expect(10 * guided.tiles * nav_level.guided.pieces <= ordinary.tiles * nav_level.ordinary.pieces);
}

test "fuzz: nav_level gives the coverage-guided run all the ground of a level like a game's" {
    quietLogs();
    const nav_level = targets.nav_level;
    var roomy = nav_level.guided;
    roomy.pieces = nav_level.ordinary.pieces;
    for ([_][]const u8{ "two-rooms-a-door-and-a-ladder.bin", "crates-on-the-move.bin", "triangles-and-a-plank.bin" }) |name| {
        const level = try navLevelSeed(name);
        const guided = try nav_level.playAt(&nav_level.guided, allocator, level);
        try std.testing.expect(guided.visits > 0);
        try std.testing.expectEqual((try nav_level.playAt(&roomy, allocator, level)).digest, guided.digest);
    }
}

// ─── The harness catches what it claims to ─────────────────────────────────

fn greedy(child: std.mem.Allocator, input: []const u8) anyerror!void {
    // A parser that believes a length field: four bytes decide the size.
    if (input.len < 4) return error.Short;
    const claimed = std.mem.readInt(u32, input[0..4], .little);
    const memory = try child.alloc(u8, claimed);
    child.free(memory);
}

fn leaky(child: std.mem.Allocator, input: []const u8) anyerror!void {
    const memory = try child.alloc(u8, 16);
    if (input.len == 0) {
        child.free(memory);
        return;
    }
    // The error path forgets its allocation.
    return error.Refused;
}

fn broken(child: std.mem.Allocator, input: []const u8) anyerror!void {
    _ = child;
    if (input.len > 0) return error.FuzzOracle;
}

/// On the CPU for 20 ms of its thread's time (Windows counts a thread's time
/// in steps of its timer's tick, 15.6 ms), two seconds of the wall clock at
/// most.
fn slow(child: std.mem.Allocator, input: []const u8) anyerror!void {
    _ = child;
    _ = input;
    const started = std.Io.Timestamp.now(std.testing.io, .cpu_thread);
    const deadline = std.Io.Timestamp.now(std.testing.io, .awake);
    while (started.durationTo(std.Io.Timestamp.now(std.testing.io, .cpu_thread)).toNanoseconds() < 20 * std.time.ns_per_ms) {
        if (deadline.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).toNanoseconds() > 2 * std.time.ns_per_s) break;
    }
}

test "fuzz harness: a parser that trusts a length field is caught past the budget" {
    const target = fuzz.Target{ .name = "greedy", .format = .binary, .run = greedy, .budget = .{ .base = 1024, .per_input_byte = 0 } };
    try std.testing.expectEqual(fuzz.Verdict.accepted, fuzz.runOne(&target, allocator, &.{ 16, 0, 0, 0 }, limits()));
    const verdict = fuzz.runOne(&target, allocator, &.{ 0, 0, 0, 0x80 }, limits());
    try std.testing.expect(verdict == .over_budget);
    try std.testing.expectEqual(@as(usize, 0x8000_0000), verdict.over_budget.requested);
}

test "fuzz harness: a leak on an error path is caught" {
    const target = fuzz.Target{ .name = "leaky", .format = .binary, .run = leaky };
    try std.testing.expectEqual(fuzz.Verdict.accepted, fuzz.runOne(&target, allocator, "", limits()));
    // Run it under an arena: the leak is the harness's finding, not the test's.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const verdict = fuzz.runOne(&target, arena.allocator(), "x", limits());
    try std.testing.expect(verdict == .leaked);
}

test "fuzz harness: a broken property and a slow input are findings; a refusal is not" {
    const oracle_target = fuzz.Target{ .name = "broken", .format = .binary, .run = broken };
    try std.testing.expect(fuzz.runOne(&oracle_target, allocator, "x", limits()) == .oracle);
    const refusing = fuzz.Target{ .name = "greedy", .format = .binary, .run = greedy };
    const refused = fuzz.runOne(&refusing, allocator, "", limits());
    try std.testing.expect(refused == .refused and !refused.failed());
    const slow_target = fuzz.Target{ .name = "slow", .format = .binary, .run = slow };
    var tight = limits();
    tight.max_input_ms = 1;
    try std.testing.expect(fuzz.runOne(&slow_target, allocator, "", tight) == .slow);
}

/// Off the CPU for 200 ms: what a busy machine does to a parser between two of
/// its steps.
fn sleeper(child: std.mem.Allocator, input: []const u8) anyerror!void {
    _ = child;
    _ = input;
    try std.Io.sleep(std.testing.io, .fromMilliseconds(200), .awake);
}

test "fuzz harness: time an input spends off the CPU does not make it slow" {
    // A runner shared with other jobs stretches the wall clock, never the work:
    // `slow` counts the CPU time of the thread that parses. The limit sits above
    // one tick of Windows' thread clock (15.6 ms), which it may charge to a
    // thread that was running for only a moment of it.
    const target = fuzz.Target{ .name = "sleeper", .format = .binary, .run = sleeper };
    var tight = limits();
    tight.max_input_ms = 50;
    try std.testing.expectEqual(fuzz.Verdict.accepted, fuzz.runOne(&target, allocator, "", tight));
}

test "fuzz harness: ZIGAME_FUZZ_ONLY picks the one target of a coverage-guided run" {
    // CI fuzzes one target at a time, each with its own --fuzz budget, from one
    // instrumented binary: every other target's guided test must step aside.
    const only = Settings{ .only = "png" };
    try std.testing.expectError(error.SkipZigTest, guidedWith(only, "jpeg"));
}

test "fuzz harness: ZIGAME_FUZZ_ONLY takes a list of targets, by spaces or commas" {
    const listed = Settings{ .only = "png, jpeg  gltf" };
    try std.testing.expect(listed.picks("png") and listed.picks("jpeg") and listed.picks("gltf"));
    try std.testing.expect(!listed.picks("hdr") and !listed.picks("pn"));
    try std.testing.expect((Settings{}).picks("hdr"));
    try std.testing.expectError(error.SkipZigTest, corpusWith(listed, "hdr"));
}

test "fuzz harness: ZIGAME_FUZZ_INPUT runs one file again, and a finding in it fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small.bin", .data = &.{ 16, 0, 0, 0 } });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "finding.bin", .data = &.{ 0, 0, 0, 0x80 } });
    const target = fuzz.Target{ .name = "greedy", .format = .binary, .run = greedy, .budget = .{ .base = 1024, .per_input_byte = 0 } };
    try replayFile(&target, tmp.dir, "small.bin");
    try std.testing.expectError(error.FuzzFindings, replayFile(&target, tmp.dir, "finding.bin"));
}

test "fuzz harness: what only the coverage-guided run does with an input is run there, and by ZIGAME_FUZZ_INPUT" {
    const target = fuzz.Target{ .name = "guided", .format = .binary, .run = greedy, .run_guided = broken };
    const input = [_]u8{ 4, 0, 0, 0, 16, 0, 0, 0 };
    try std.testing.expectEqual(fuzz.Verdict.accepted, fuzz.runOne(&target, allocator, input[4..], limits()));
    var smith: std.testing.Smith = .{ .in = &input };
    try std.testing.expectError(error.FuzzFinding, fuzz.smithOne(.{ .target = &target, .limits = limits(), .parent = allocator }, &smith));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small.bin", .data = input[4..] });
    try std.testing.expectError(error.FuzzFindings, replayFile(&target, tmp.dir, "small.bin"));
}

test "fuzz harness: a corpus run with a finding fails" {
    const target = fuzz.Target{ .name = "greedy", .format = .binary, .run = greedy, .budget = .{ .base = 1 << 20, .per_input_byte = 0 } };
    const seeds = [_]fuzz.Seed{.{ .name = "small", .bytes = &.{ 8, 0, 0, 0 } }};
    // Variants of a four-byte length field reach 0xffffffff quickly.
    try std.testing.expectError(error.FuzzFindings, fuzz.runCorpus(&target, allocator, &seeds, .{ .iterations = 300, .seed = 1, .limits = limits(), .report_limit = 0 }));
}

// ─── Per target: corpus mode and coverage-guided (one block per target) ────
// generated-targets-begin

test "fuzz: png, corpus mode" {
    try corpusMode("png");
}
test "fuzz: png, coverage-guided" {
    try coverageGuided("png");
}
test "fuzz harness: the PNG repair puts back every CRC an edit broke" {
    const seed = corpus.seedsOf("png")[0].bytes;
    const edited = try allocator.dupe(u8, seed);
    defer allocator.free(edited);
    edited[png.signature.len + 8 + 3] ^= 0x40; // a byte of IHDR's width
    var broken_chunks = try png.ChunkIterator.init(edited);
    try std.testing.expectError(error.BadCrc, broken_chunks.next());
    targets.png.target.repair.?(edited);
    var chunks = try png.ChunkIterator.init(edited);
    while (try chunks.next()) |_| {}
}

test "fuzz: jpeg, corpus mode" {
    try corpusMode("jpeg");
}
test "fuzz: jpeg, coverage-guided" {
    try coverageGuided("jpeg");
}

test "fuzz: hdr, corpus mode" {
    try corpusMode("hdr");
}
test "fuzz: hdr, coverage-guided" {
    try coverageGuided("hdr");
}

test "fuzz: gltf, corpus mode" {
    try corpusMode("gltf");
}
test "fuzz: gltf, coverage-guided" {
    try coverageGuided("gltf");
}

test "fuzz: scene, corpus mode" {
    try corpusMode("scene");
}
test "fuzz: scene, coverage-guided" {
    try coverageGuided("scene");
}

test "fuzz: prefab_scene, corpus mode" {
    try corpusMode("prefab_scene");
}
test "fuzz: prefab_scene, coverage-guided" {
    try coverageGuided("prefab_scene");
}

test "fuzz: prefab_file, corpus mode" {
    try corpusMode("prefab_file");
}
test "fuzz: prefab_file, coverage-guided" {
    try coverageGuided("prefab_file");
}

test "fuzz: places, corpus mode" {
    try corpusMode("places");
}
test "fuzz: places, coverage-guided" {
    try coverageGuided("places");
}

test "fuzz: tilemap, corpus mode" {
    try corpusMode("tilemap");
}
test "fuzz: tilemap, coverage-guided" {
    try coverageGuided("tilemap");
}

test "fuzz: update_manifest, corpus mode" {
    try corpusMode("update_manifest");
}
test "fuzz: update_manifest, coverage-guided" {
    try coverageGuided("update_manifest");
}

test "fuzz: replay, corpus mode" {
    try corpusMode("replay");
}
test "fuzz: replay, coverage-guided" {
    try coverageGuided("replay");
}

test "fuzz: project_json, corpus mode" {
    try corpusMode("project_json");
}
test "fuzz: project_json, coverage-guided" {
    try coverageGuided("project_json");
}

test "fuzz: import_sidecar, corpus mode" {
    try corpusMode("import_sidecar");
}
test "fuzz: import_sidecar, coverage-guided" {
    try coverageGuided("import_sidecar");
}

test "fuzz: material, corpus mode" {
    try corpusMode("material");
}
test "fuzz: material, coverage-guided" {
    try coverageGuided("material");
}

test "fuzz: strings, corpus mode" {
    try corpusMode("strings");
}
test "fuzz: strings, coverage-guided" {
    try coverageGuided("strings");
}

test "fuzz: loose_json, corpus mode" {
    try corpusMode("loose_json");
}
test "fuzz: loose_json, coverage-guided" {
    try coverageGuided("loose_json");
}

test "fuzz: save, corpus mode" {
    try corpusMode("save");
}
test "fuzz: save, coverage-guided" {
    try coverageGuided("save");
}

test "fuzz: tar, corpus mode" {
    try corpusMode("tar");
}
test "fuzz: tar, coverage-guided" {
    try coverageGuided("tar");
}

test "fuzz: pe_header, corpus mode" {
    try corpusMode("pe_header");
}
test "fuzz: pe_header, coverage-guided" {
    try coverageGuided("pe_header");
}

test "fuzz: net_packet, corpus mode" {
    try corpusMode("net_packet");
}
test "fuzz: net_packet, coverage-guided" {
    try coverageGuided("net_packet");
}

test "fuzz: zip, corpus mode" {
    try corpusMode("zip");
}
test "fuzz: zip, coverage-guided" {
    try coverageGuided("zip");
}

test "fuzz: packed_file, corpus mode" {
    try corpusMode("packed_file");
}
test "fuzz: packed_file, coverage-guided" {
    try coverageGuided("packed_file");
}

test "fuzz: credits, corpus mode" {
    try corpusMode("credits");
}
test "fuzz: credits, coverage-guided" {
    try coverageGuided("credits");
}

test "fuzz: moves, corpus mode" {
    try corpusMode("moves");
}
test "fuzz: moves, coverage-guided" {
    try coverageGuided("moves");
}

test "fuzz: procgen_graph, corpus mode" {
    try corpusMode("procgen_graph");
}
test "fuzz: procgen_graph, coverage-guided" {
    try coverageGuided("procgen_graph");
}

test "fuzz: wfc, corpus mode" {
    try corpusMode("wfc");
}
test "fuzz: wfc, coverage-guided" {
    try coverageGuided("wfc");
}

test "fuzz: procgen_edits, corpus mode" {
    try corpusMode("procgen_edits");
}
test "fuzz: procgen_edits, coverage-guided" {
    try coverageGuided("procgen_edits");
}

test "fuzz: sound_recipe, corpus mode" {
    try corpusMode("sound_recipe");
}
test "fuzz: sound_recipe, coverage-guided" {
    try coverageGuided("sound_recipe");
}

test "fuzz: progress, corpus mode" {
    try corpusMode("progress");
}
test "fuzz: progress, coverage-guided" {
    try coverageGuided("progress");
}

test "fuzz: subtitles, corpus mode" {
    try corpusMode("subtitles");
}
test "fuzz: subtitles, coverage-guided" {
    try coverageGuided("subtitles");
}

test "fuzz: player_settings, corpus mode" {
    try corpusMode("player_settings");
}
test "fuzz: player_settings, coverage-guided" {
    try coverageGuided("player_settings");
}

test "fuzz: cube_lut, corpus mode" {
    try corpusMode("cube_lut");
}
test "fuzz: cube_lut, coverage-guided" {
    try coverageGuided("cube_lut");
}

test "fuzz: model_picture, corpus mode" {
    try corpusMode("model_picture");
}
test "fuzz: model_picture, coverage-guided" {
    try coverageGuided("model_picture");
}

test "fuzz: draco, corpus mode" {
    try corpusMode("draco");
}
test "fuzz: draco, coverage-guided" {
    try coverageGuided("draco");
}

test "fuzz: meshopt, corpus mode" {
    try corpusMode("meshopt");
}
test "fuzz: meshopt, coverage-guided" {
    try coverageGuided("meshopt");
}

test "fuzz: ktx2, corpus mode" {
    try corpusMode("ktx2");
}
test "fuzz: ktx2, coverage-guided" {
    try coverageGuided("ktx2");
}

test "fuzz: webp, corpus mode" {
    try corpusMode("webp");
}
test "fuzz: webp, coverage-guided" {
    try coverageGuided("webp");
}

test "fuzz: packed_model, corpus mode" {
    try corpusMode("packed_model");
}
test "fuzz: packed_model, coverage-guided" {
    try coverageGuided("packed_model");
}

test "fuzz: garment, corpus mode" {
    try corpusMode("garment");
}
test "fuzz: garment, coverage-guided" {
    try coverageGuided("garment");
}
test "fuzz: crowd_state, corpus mode" {
    try corpusMode("crowd_state");
}
test "fuzz: crowd_state, coverage-guided" {
    try coverageGuided("crowd_state");
}
test "fuzz: saved_coat, corpus mode" {
    try corpusMode("saved_coat");
}
test "fuzz: saved_coat, coverage-guided" {
    try coverageGuided("saved_coat");
}
test "fuzz: engine_release, corpus mode" {
    try corpusMode("engine_release");
}
test "fuzz: engine_release, coverage-guided" {
    try coverageGuided("engine_release");
}
test "fuzz: animation_states, corpus mode" {
    try corpusMode("animation_states");
}
test "fuzz: animation_states, coverage-guided" {
    try coverageGuided("animation_states");
}
test "fuzz: effect_file, corpus mode" {
    try corpusMode("effect_file");
}
test "fuzz: effect_file, coverage-guided" {
    try coverageGuided("effect_file");
}
test "fuzz: cue, corpus mode" {
    try corpusMode("cue");
}
test "fuzz: cue, coverage-guided" {
    try coverageGuided("cue");
}
test "fuzz: script_words, corpus mode" {
    try corpusMode("script_words");
}
test "fuzz: script_words, coverage-guided" {
    try coverageGuided("script_words");
}

test "fuzz: named_looks, corpus mode" {
    try corpusMode("named_looks");
}

test "fuzz: named_looks, coverage-guided" {
    try coverageGuided("named_looks");
}

test "fuzz: ui_data, corpus mode" {
    try corpusMode("ui_data");
}
test "fuzz: ui_data, coverage-guided" {
    try coverageGuided("ui_data");
}

test "fuzz: ui_font, corpus mode" {
    try corpusMode("ui_font");
}
test "fuzz: ui_font, coverage-guided" {
    try coverageGuided("ui_font");
}

test "fuzz: ui_screen, corpus mode" {
    try corpusMode("ui_screen");
}
test "fuzz: ui_screen, coverage-guided" {
    try coverageGuided("ui_screen");
}

test "fuzz: ui_text, corpus mode" {
    try corpusMode("ui_text");
}
test "fuzz: ui_text, coverage-guided" {
    try coverageGuided("ui_text");
}
test "fuzz: timeline, corpus mode" {
    try corpusMode("timeline");
}
test "fuzz: timeline, coverage-guided" {
    try coverageGuided("timeline");
}
test "fuzz: talk, corpus mode" {
    try corpusMode("talk");
}
test "fuzz: talk, coverage-guided" {
    try coverageGuided("talk");
}
test "fuzz: quest, corpus mode" {
    try corpusMode("quest");
}
test "fuzz: quest, coverage-guided" {
    try coverageGuided("quest");
}
test "fuzz: creature, corpus mode" {
    try corpusMode("creature");
}
test "fuzz: creature, coverage-guided" {
    try coverageGuided("creature");
}
test "fuzz: skeleton_body, corpus mode" {
    try corpusMode("skeleton_body");
}
test "fuzz: skeleton_body, coverage-guided" {
    try coverageGuided("skeleton_body");
}
test "fuzz: pose_file, corpus mode" {
    try corpusMode("pose_file");
}
test "fuzz: pose_file, coverage-guided" {
    try coverageGuided("pose_file");
}
test "fuzz: clip_file, corpus mode" {
    try corpusMode("clip_file");
}
test "fuzz: clip_file, coverage-guided" {
    try coverageGuided("clip_file");
}

test "fuzz: engine_list, corpus mode" {
    try corpusMode("engine_list");
}
test "fuzz: engine_list, coverage-guided" {
    try coverageGuided("engine_list");
}

test "fuzz: old_names, corpus mode" {
    try corpusMode("old_names");
}
test "fuzz: old_names, coverage-guided" {
    try coverageGuided("old_names");
}
test "fuzz: old_script, corpus mode" {
    try corpusMode("old_script");
}
test "fuzz: old_script, coverage-guided" {
    try coverageGuided("old_script");
}
test "fuzz: old_script_play, corpus mode" {
    try corpusMode("old_script_play");
}
test "fuzz: old_script_play holds most scripts against what they said" {
    quietLogs();
    var random: std.Random.DefaultPrng = .init(default_seed);
    var input: [96]u8 = undefined;
    const scripts = 40;
    var held: usize = 0;
    for (0..scripts) |_| {
        random.random().bytes(&input);
        const shown = try targets.old_script_play.play(allocator, &input);
        if (shown.said >= 3 and shown.rewritten and shown.kept) held += 1;
    }
    if (held * 2 >= scripts) return;
    std.debug.print("only {d} of {d} scripts said something that was held against the others\n", .{ held, scripts });
    return error.ShowsTooLittle;
}
test "fuzz: old_script_play, coverage-guided" {
    try coverageGuided("old_script_play");
}
test "fuzz: old_calls, corpus mode" {
    try corpusMode("old_calls");
}
test "fuzz: old_calls, coverage-guided" {
    try coverageGuided("old_calls");
}
test "fuzz: format_steps, corpus mode" {
    try corpusMode("format_steps");
}
test "fuzz: format_steps, coverage-guided" {
    try coverageGuided("format_steps");
}
test "fuzz: json_rewrite, corpus mode" {
    try corpusMode("json_rewrite");
}
test "fuzz: json_rewrite, coverage-guided" {
    try coverageGuided("json_rewrite");
}
test "fuzz: shader, corpus mode" {
    try corpusMode("shader");
}
test "fuzz: shader, coverage-guided" {
    try coverageGuided("shader");
}

// generated-targets-end

test "fuzz: nav_level, corpus mode" {
    try corpusMode("nav_level");
}
test "fuzz: nav_level, coverage-guided" {
    try coverageGuided("nav_level");
}

test "fuzz: height_map, corpus mode" {
    try corpusMode("height_map");
}
test "fuzz: height_map, coverage-guided" {
    try coverageGuided("height_map");
}
