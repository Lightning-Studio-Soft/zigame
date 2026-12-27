//! **Fuzzing every parser that reads a stranger's file** (docs/TESTING.md ->
//! "Fuzzing"). A project is plain files, and people share
//! projects, models, pictures, saves and bug-report replays; every reader of
//! those files is fed input nobody at zigame wrote. The rule this harness holds
//! each of them to: **on any bytes at all, return — a value or an error —
//! never panic, never hang, never let the file decide how much memory it takes,
//! and never leak on the way out.**
//!
//! Two drivers share one set of targets (`targets.zig`):
//!
//! - **Corpus mode** (`runCorpus`), in the plain `zig build test` and in
//!   `zig build fuzz`: every seed under `tests/fuzz/<target>/` as it is, then N
//!   deterministic variants of them (`mutator.zig`: byte edits, the integers that
//!   break length fields, and edits of a JSON document's TREE, so a variant still
//!   parses and reaches the loader's own checks). The same seed and iteration are
//!   the same bytes everywhere, so CI exercises every parser on every run without
//!   a fuzzer and a failure is a (target, seed, iteration) triple.
//! - **Coverage-guided** (`smithOne`), the same targets through
//!   `std.testing.fuzz`: `zig build fuzz --fuzz=<amount>` on a 64-bit Linux host
//!   (this Zig pin has no `--fuzz` on Windows).
//!
//! Every input runs under a `BoundedAllocator` (the budget is `Budget.bytesFor`
//! the input's length), against its thread's CPU time (`Limits.max_input_ms`),
//! and under a `Watchdog` thread that ends the process with the input on stderr
//! if one case outlives `Limits.hang_ms` of wall time — a hang cannot report
//! itself. What a target returns decides the rest: success or any error is a
//! verdict the parser was allowed to reach; `error.FuzzOracle` is a broken
//! property (a file the engine wrote that it cannot read back).
const std = @import("std");
const builtin = @import("builtin");

pub const bounded_allocator = @import("bounded_allocator.zig");
pub const mutator = @import("mutator.zig");
pub const BoundedAllocator = bounded_allocator.BoundedAllocator;
pub const Mutator = mutator.Mutator;
pub const Format = mutator.Format;

const Allocator = std.mem.Allocator;

/// How much memory one input may make a parser hold: a fixed floor for the
/// parser's own tables plus a multiple of the input's length. A reader whose
/// allocation follows the FILE'S NUMBERS rather than its SIZE crosses it the
/// first time a length field is mutated.
pub const Budget = struct {
    base: usize = 16 << 20,
    per_input_byte: usize = 256,

    pub fn bytesFor(self: Budget, input_len: usize) usize {
        return self.base +| (self.per_input_byte *| input_len);
    }
};

/// The error a target returns when a property it checks is broken (for
/// example: the engine wrote a file it then refused to read). Any other error
/// is a refusal, which is what a parser is for.
pub const OracleError = error{FuzzOracle};

/// One parser, as the harness drives it.
pub const Target = struct {
    name: []const u8,
    format: Format,
    /// Parse `input` with `allocator`, use the result the way the engine would,
    /// free everything, and return. Errors are allowed verdicts except
    /// `error.FuzzOracle`.
    run: *const fn (allocator: Allocator, input: []const u8) anyerror!void,
    /// What the coverage-guided run does instead: less with each input, for a
    /// target that takes too long in the binary instrumented for it.
    run_guided: ?*const fn (allocator: Allocator, input: []const u8) anyerror!void = null,
    budget: Budget = .{},
    /// One variant is made for every so many that are asked for: more than 1
    /// for a target that does far more with an input than read it.
    share: usize = 1,
    /// Variants are cut to this length (a seed may be longer).
    max_input_bytes: usize = 64 * 1024,
    /// Tokens the mutator inserts and renames keys to (component names, keys).
    dictionary: []const []const u8 = &.{},
    /// Fix up a variant so it passes a checksum the parser would otherwise
    /// refuse it on first (a PNG chunk's CRC), so edits reach the logic behind.
    repair: ?*const fn (bytes: []u8) void = null,
    /// A structure-aware edit (a GLB's JSON chunk, a PNG's pixels); null
    /// falls back to the generic mutator.
    mutate: ?*const fn (edits: *Mutator, allocator: Allocator, input: []const u8) error{OutOfMemory}!?[]u8 = null,

    /// The target as the coverage-guided run has it.
    pub fn forGuided(self: *const Target) Target {
        var guided = self.*;
        guided.run = self.run_guided orelse self.run;
        return guided;
    }
};

/// The clock and the ceilings one run is held to.
pub const Limits = struct {
    io: std.Io,
    /// One input that keeps its thread on the CPU longer than this fails as
    /// `slow`. CPU time, not the wall clock: a machine busy with other work
    /// stretches the wall clock, never the work. Ten times the slowest case any
    /// target has taken on a CI runner (a garment of tens of thousands of
    /// particles stepped, about 1 s); a real file parses in milliseconds.
    max_input_ms: u64 = 10_000,
    /// One input running longer than this, by the wall clock, ends the process
    /// (the watchdog): a hang cannot return to report itself.
    hang_ms: u64 = 60_000,
};

/// What one input did.
pub const Verdict = union(enum) {
    /// The parser took it.
    accepted,
    /// The parser refused it with this error: allowed.
    refused: anyerror,
    /// The parser asked for more memory than the budget.
    over_budget: BoundedAllocator.Refusal,
    /// Allocations still live after the target returned.
    leaked: usize,
    /// The input took this many milliseconds.
    slow: u64,
    /// The target's property check failed (`error.FuzzOracle`).
    oracle,

    /// Whether this verdict is a finding.
    pub fn failed(self: Verdict) bool {
        return switch (self) {
            .accepted, .refused => false,
            .over_budget, .leaked, .slow, .oracle => true,
        };
    }
};

/// A verdict and what it cost.
pub const Measured = struct {
    verdict: Verdict,
    /// The most memory the parser held at once.
    peak_bytes: usize,
    /// The CPU time its thread spent on it.
    elapsed_ms: u64,
};

/// Run one input through `target` under the budget and the clock.
pub fn runOne(target: *const Target, parent: Allocator, input: []const u8, limits: Limits) Verdict {
    return runMeasured(target, parent, input, limits).verdict;
}

/// `runOne`, with the peak memory and the time it took.
pub fn runMeasured(target: *const Target, parent: Allocator, input: []const u8, limits: Limits) Measured {
    var bounded = BoundedAllocator.init(parent, target.budget.bytesFor(input.len));
    const started = std.Io.Timestamp.now(limits.io, .cpu_thread);
    const outcome = target.run(bounded.allocator(), input);
    const elapsed_ns = started.durationTo(std.Io.Timestamp.now(limits.io, .cpu_thread)).toNanoseconds();
    const elapsed_ms: u64 = @intCast(@max(0, @divFloor(elapsed_ns, std.time.ns_per_ms)));
    return .{ .verdict = judge(outcome, &bounded, elapsed_ms, limits), .peak_bytes = bounded.peak, .elapsed_ms = elapsed_ms };
}

fn judge(outcome: anyerror!void, bounded: *const BoundedAllocator, elapsed_ms: u64, limits: Limits) Verdict {
    if (bounded.refused) |refusal| return .{ .over_budget = refusal };
    if (bounded.live_count != 0) return .{ .leaked = bounded.live_count };
    if (outcome) |_| {} else |err| {
        if (err == error.FuzzOracle) return .oracle;
    }
    if (elapsed_ms > limits.max_input_ms) return .{ .slow = elapsed_ms };
    if (outcome) |_| return .accepted else |err| return .{ .refused = err };
}

/// Where a case came from, for the report.
pub const Case = struct {
    target: []const u8,
    /// The seed file's name for a seed run as-is; null for a variant.
    seed_name: ?[]const u8 = null,
    seed: u64 = 0,
    iteration: usize = 0,
    /// An input `std.testing.fuzz` chose (no seed or iteration to name).
    guided: bool = false,
};

/// Print a finding: what happened, where it came from, the input.
pub fn report(case: Case, verdict: Verdict, input: []const u8) void {
    var buffer: [256]u8 = undefined;
    const what = describe(&buffer, verdict);
    if (case.seed_name) |name| {
        std.debug.print("\nfuzz: {s}: {s}\n  seed file tests/fuzz/{s}/{s} ({d} bytes)\n", .{ case.target, what, case.target, name, input.len });
    } else if (case.guided) {
        std.debug.print("\nfuzz: {s}: {s}\n  an input the coverage-guided fuzzer chose ({d} bytes)\n", .{ case.target, what, input.len });
    } else {
        std.debug.print("\nfuzz: {s}: {s}\n  variant: ZIGAME_FUZZ_SEED=0x{x} iteration {d} ({d} bytes)\n", .{ case.target, what, case.seed, case.iteration, input.len });
    }
    std.debug.print("  input: ", .{});
    printEscaped(input, 512);
    std.debug.print("\n", .{});
}

fn describe(buffer: []u8, verdict: Verdict) []const u8 {
    return switch (verdict) {
        .accepted => "accepted",
        .refused => |err| std.fmt.bufPrint(buffer, "refused ({s})", .{@errorName(err)}) catch "refused",
        .over_budget => |refusal| std.fmt.bufPrint(buffer, "asked for {d} more bytes holding {d} (past the budget)", .{ refusal.requested, refusal.live }) catch "past the budget",
        .leaked => |count| std.fmt.bufPrint(buffer, "{d} allocations still live after it returned (a leak)", .{count}) catch "a leak",
        .slow => |ms| std.fmt.bufPrint(buffer, "took {d} ms (the limit is a hang in waiting)", .{ms}) catch "slow",
        .oracle => "broke its property (the engine could not read back what it wrote)",
    };
}

/// `bytes` as a Zig string literal body, cut at `limit` bytes.
pub fn printEscaped(bytes: []const u8, limit: usize) void {
    const shown = bytes[0..@min(bytes.len, limit)];
    std.debug.print("\"", .{});
    for (shown) |byte| switch (byte) {
        '\n' => std.debug.print("\\n", .{}),
        '\r' => std.debug.print("\\r", .{}),
        '\t' => std.debug.print("\\t", .{}),
        '"' => std.debug.print("\\\"", .{}),
        '\\' => std.debug.print("\\\\", .{}),
        0x20...0x21, 0x23...0x5b, 0x5d...0x7e => std.debug.print("{c}", .{byte}),
        else => std.debug.print("\\x{x:0>2}", .{byte}),
    };
    std.debug.print("\"", .{});
    if (bytes.len > limit) std.debug.print("... ({d} more bytes)", .{bytes.len - limit});
}

// ─── Corpus mode ───────────────────────────────────────────────────────────

/// A seed file of a target's corpus.
pub const Seed = struct {
    name: []const u8,
    bytes: []const u8,
};

/// How long a corpus run is and where it starts.
pub const RunOptions = struct {
    /// Variants to make after the seeds themselves, before `Target.share`.
    iterations: usize,
    seed: u64,
    limits: Limits,
    /// When set, every input is written here before it runs, so the input
    /// that crashed the process is on disk afterwards (a panic cannot report).
    current_path: ?[]const u8 = null,
    /// How many findings are printed in full (the rest are counted).
    report_limit: usize = 8,
    /// Make variants up to this iteration without running them, then run only
    /// it (after writing it to `current_path`): how a finding the report
    /// named is brought back as a file (`ZIGAME_FUZZ_REPRO`).
    repro_iteration: ?usize = null,
};

/// What a corpus run did, for the summary line.
pub const Summary = struct {
    cases: usize = 0,
    accepted: usize = 0,
    refused: usize = 0,
    failures: usize = 0,
    /// The most memory any one case held.
    peak_bytes: usize = 0,
    /// The longest any one case took.
    slowest_ms: u64 = 0,
};

/// **The deterministic mode**: every seed as-is, then `options.iterations`
/// variants. Returns `error.FuzzFindings` after counting every finding and
/// printing the first `options.report_limit` in full.
pub fn runCorpus(target: *const Target, parent: Allocator, seeds: []const Seed, options: RunOptions) !Summary {
    var seed_bytes: std.ArrayList([]const u8) = .empty;
    defer seed_bytes.deinit(parent);
    for (seeds) |seed| try seed_bytes.append(parent, seed.bytes);

    var watchdog: Watchdog = .{ .limits = options.limits, .target = target.name, .seed = options.seed };
    const thread = std.Thread.spawn(.{}, Watchdog.watch, .{&watchdog}) catch null;
    defer if (thread) |running| {
        watchdog.stop.store(true, .release);
        running.join();
    };

    var summary: Summary = .{};
    if (options.repro_iteration == null) {
        for (seeds) |seed| {
            const case = Case{ .target = target.name, .seed_name = seed.name };
            try runCase(target, parent, case, seed.bytes, options, &watchdog, &summary);
        }
    }
    if (seeds.len == 0) return summary;

    var prng = std.Random.DefaultPrng.init(options.seed);
    var edits = Mutator{ .random = prng.random(), .seeds = seed_bytes.items, .dictionary = target.dictionary };
    const last = if (options.repro_iteration) |wanted| wanted + 1 else options.iterations / target.share;
    for (0..last) |iteration| {
        const base = seed_bytes.items[edits.random.uintLessThan(usize, seed_bytes.items.len)];
        const variant = try makeVariant(target, &edits, parent, base);
        defer parent.free(variant);
        if (options.repro_iteration) |wanted| {
            if (iteration != wanted) continue;
        }
        const case = Case{ .target = target.name, .seed = options.seed, .iteration = iteration };
        try runCase(target, parent, case, variant, options, &watchdog, &summary);
    }
    if (summary.failures != 0) return error.FuzzFindings;
    return summary;
}

/// One variant of `base`, repaired, owned by `allocator`.
pub fn makeVariant(target: *const Target, edits: *Mutator, allocator: Allocator, base: []const u8) error{OutOfMemory}![]u8 {
    const variant = blk: {
        if (target.mutate) |custom| {
            if (edits.random.boolean()) {
                if (try custom(edits, allocator, base)) |bytes| break :blk bytes;
            }
        }
        break :blk try edits.mutate(allocator, base, target.format, target.max_input_bytes);
    };
    if (target.repair) |repair| repair(variant);
    return variant;
}

fn runCase(target: *const Target, parent: Allocator, case: Case, input: []const u8, options: RunOptions, watchdog: *Watchdog, summary: *Summary) !void {
    if (options.current_path) |path| writeCurrent(options.limits.io, path, input);
    watchdog.begin(case, input);
    const measured = runMeasured(target, parent, input, options.limits);
    watchdog.end();
    const verdict = measured.verdict;
    summary.cases += 1;
    summary.peak_bytes = @max(summary.peak_bytes, measured.peak_bytes);
    summary.slowest_ms = @max(summary.slowest_ms, measured.elapsed_ms);
    switch (verdict) {
        .accepted => summary.accepted += 1,
        .refused => summary.refused += 1,
        else => {
            summary.failures += 1;
            if (summary.failures <= options.report_limit) report(case, verdict, input);
        },
    }
}

fn writeCurrent(io: std.Io, path: []const u8, input: []const u8) void {
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = input }) catch {};
}

/// **The hang detector**: a thread that watches the case in flight and ends
/// the process, with the case and its input on stderr, when one outlives
/// `Limits.hang_ms`. The main thread is stuck by definition, so nothing else
/// could say which input did it.
pub const Watchdog = struct {
    limits: Limits,
    target: []const u8,
    seed: u64,
    stop: std.atomic.Value(bool) = .init(false),
    /// Monotonic nanoseconds the case in flight started at; 0 when idle.
    started_ns: std.atomic.Value(i64) = .init(0),
    iteration: usize = 0,
    seed_name: ?[]const u8 = null,
    input: []const u8 = &.{},
    /// Watching the coverage-guided fuzzer's inputs (no seed or iteration).
    guided: bool = false,

    fn begin(self: *Watchdog, case: Case, input: []const u8) void {
        self.target = case.target;
        self.iteration = case.iteration;
        self.seed_name = case.seed_name;
        self.input = input;
        self.started_ns.store(self.now(), .release);
    }

    fn end(self: *Watchdog) void {
        self.started_ns.store(0, .release);
    }

    fn now(self: *const Watchdog) i64 {
        // Never 0, which means idle.
        return @intCast(@max(1, @as(i96, std.Io.Timestamp.now(self.limits.io, .awake).nanoseconds)));
    }

    fn watch(self: *Watchdog) void {
        while (!self.stop.load(.acquire)) {
            std.Io.sleep(self.limits.io, .fromMilliseconds(100), .awake) catch {};
            const started = self.started_ns.load(.acquire);
            if (started == 0) continue;
            const elapsed_ms = @divFloor(self.now() - started, std.time.ns_per_ms);
            if (elapsed_ms < self.limits.hang_ms) continue;
            const case = Case{ .target = self.target, .seed_name = self.seed_name, .seed = self.seed, .iteration = self.iteration, .guided = self.guided };
            report(case, .{ .slow = @intCast(elapsed_ms) }, self.input);
            std.debug.print("fuzz: {s}: the case above is still running after {d} ms: a hang. Ending the process.\n", .{ self.target, elapsed_ms });
            std.process.exit(3);
        }
    }
};

// ─── Coverage-guided mode (`std.testing.fuzz`) ─────────────────────────────

/// The largest input the coverage-guided mode builds.
pub const max_smith_input: usize = 64 * 1024;

/// Encode seeds the way `std.testing.Smith` reads a slice (a little-endian
/// `u32` length, then the bytes), for `std.testing.fuzz`'s `corpus`. Caller
/// frees each entry and the list.
pub fn smithCorpus(allocator: Allocator, seeds: []const Seed) error{OutOfMemory}![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |entry| allocator.free(entry);
        list.deinit(allocator);
    }
    for (seeds) |seed| {
        const len = @min(seed.bytes.len, max_smith_input);
        const entry = try allocator.alloc(u8, 4 + len);
        std.mem.writeInt(u32, entry[0..4], @intCast(len), .little);
        @memcpy(entry[4..], seed.bytes[0..len]);
        try list.append(allocator, entry);
    }
    return list.toOwnedSlice(allocator);
}

/// Free what `smithCorpus` returned.
pub fn freeSmithCorpus(allocator: Allocator, corpus: [][]const u8) void {
    for (corpus) |entry| allocator.free(entry);
    allocator.free(corpus);
}

/// What `std.testing.fuzz` hands a test: the target and the clock.
pub const SmithContext = struct {
    target: *const Target,
    limits: Limits,
    parent: Allocator,
};

var smith_buffer: [max_smith_input]u8 = undefined;

/// The coverage-guided run's watchdog, in a fuzzing build only: started with the
/// first input and alive until the process ends. A hang is then a finding with
/// its input, as in corpus mode (the process ends with code 3 and Zig's fuzzer
/// keeps the input), not a run that only stops when its CI step runs out of time.
var guided_watchdog: Watchdog = undefined;
var guided_watchdog_state: enum { idle, watching, unavailable } = .idle;
/// The watchdog's own `Io`: the test runner makes its own again for every test.
var guided_watchdog_io: std.Io.Threaded = .init_single_threaded;

fn guidedWatchdog(context: SmithContext) ?*Watchdog {
    if (!builtin.fuzz) return null;
    switch (guided_watchdog_state) {
        .watching => return &guided_watchdog,
        .unavailable => return null,
        .idle => {},
    }
    var limits = context.limits;
    limits.io = guided_watchdog_io.io();
    guided_watchdog = .{ .limits = limits, .target = context.target.name, .seed = 0, .guided = true };
    const thread = std.Thread.spawn(.{}, Watchdog.watch, .{&guided_watchdog}) catch {
        guided_watchdog_state = .unavailable;
        return null;
    };
    thread.detach();
    guided_watchdog_state = .watching;
    return &guided_watchdog;
}

/// One coverage-guided input: the bytes the fuzzer chose, run through the
/// same verdict as corpus mode. A finding is an error, which the fuzzer
/// records as a crash with its input.
pub fn smithOne(context: SmithContext, smith: *std.testing.Smith) anyerror!void {
    const len = smith.slice(&smith_buffer);
    const input = smith_buffer[0..len];
    const watchdog = guidedWatchdog(context);
    if (watchdog) |watching| watching.begin(.{ .target = context.target.name, .guided = true }, input);
    const target = context.target.forGuided();
    const verdict = runOne(&target, context.parent, input, context.limits);
    if (watchdog) |watching| watching.end();
    if (verdict.failed()) {
        report(.{ .target = context.target.name, .guided = true }, verdict, input);
        return error.FuzzFinding;
    }
}

test {
    _ = @import("bounded_allocator.zig");
    _ = @import("mutator.zig");
    _ = @import("world_gen.zig");
    _ = @import("fuzz_tests.zig");
    _ = @import("properties_tests.zig");
}
