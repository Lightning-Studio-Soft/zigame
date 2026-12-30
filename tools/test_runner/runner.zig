//! zigame's test runner: Zig's own (`lib/compiler/test_runner.zig` of the
//! pinned build, MIT: THIRD_PARTY_NOTICES.md -> "Zig standard library and
//! runtime") plus what lets one test binary run as several processes at once
//! (docs/TESTING.md -> "Shards"):
//!
//!   --shard=i/n       run only shard i of n (`shard.zig` says which tests)
//!   --weights=<file>  what the heaviest files (or tests) cost, dealt out first
//!   --first=<file>    words, one a line: the files are dealt, and run, in the
//!                     order of the first word their tests' names hold
//!   --own=<file>      tests' whole names, one a line: each is dealt by itself
//!                     and run before every file, and the others' --seconds
//!                     begin after them
//!   --own-seconds=<n> start none of those once the first one started n seconds ago
//!   --seconds=<n>     start no test once the first one started n seconds ago:
//!                     each one left counts as skipped, and `--times` names it
//!   --world=<dir>     this process's own temp folder, home, app-data and XDG
//!                     in a new folder of a random name under <dir>, removed
//!                     at the end, so no two processes share one; settings
//!                     paths from outside are dropped
//!   --leave=<file>    tests' whole names, one a line: leave these out, as another
//!                     program of this run ran them and they passed there.
//!                     `--times` names each as `# elsewhere <name>`
//!   --words=<file>    run nothing: say which of these words, one a line, no test of
//!                     this binary has in its name, and end with 1 for any
//!   --left=<file>     write those there instead, for the next binary's --words
//!   --times=<file>    append `# started <name>` as each test starts and
//!                     `<nanoseconds>\t<name>` when it ends, so a process
//!                     killed mid-test leaves the name of the test it was in,
//!                     `# passed <name>` after one that passed,
//!                     `# left <name>` for a test `--seconds` left no time for,
//!                     `# of <n>` first of all, how many tests this binary has,
//!                     and to `<file>.cpu` what each cost besides its wall
//!                     time (CPU, programs, memory: `recordUsage`), then a
//!                     line for the whole process
//!
//! Under `--listen=-` (how `zig build` runs it) a shard reports only its own
//! tests and the build runner's indexes count within the shard, so the build's
//! totals are the whole suite's. Everything else is upstream's: after a Zig
//! bump, compare with the new upstream file.
const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const fatal = std.process.fatal;
const testing = std.testing;
const assert = std.debug.assert;
const panic = std.debug.panic;
const fuzz_abi = std.Build.abi.fuzz;
const shard_mod = @import("shard.zig");

pub const std_options: std.Options = .{
    .logFn = log,
};

/// **On a Mac a stack trace is read off the frame pointers** (`std.debug` asks its root for this).
/// The tests' allocator takes a trace of every allocation, and std unwinds each frame of one
/// through the binary's DWARF there: most of what a test that allocates cost. Apple's arm64 keeps a
/// frame pointer in every function, so the addresses are the same (`harness/bench_tests.zig`
/// compares them), and a leak still names the lines that made it.
pub const debug = if (builtin.os.tag.isDarwin()) struct {
    pub const SelfInfo = struct {
        binary: Binary,

        const Binary = std.debug.TargetInfo(builtin.os.tag, builtin.cpu.arch);
        const Error = std.debug.SelfInfoError;

        pub const init: SelfInfo = .{ .binary = .init };
        pub const can_unwind = false;

        pub fn deinit(info: *SelfInfo, io: Io) void {
            info.binary.deinit(io);
        }

        pub fn getSymbols(info: *SelfInfo, io: Io, symbol_allocator: std.mem.Allocator, text_arena: std.mem.Allocator, address: usize, inline_callers: bool, symbols: *std.ArrayList(std.debug.Symbol)) Error!void {
            return info.binary.getSymbols(io, symbol_allocator, text_arena, address, inline_callers, symbols);
        }

        pub fn getModuleName(info: *SelfInfo, io: Io, address: usize) Error![]const u8 {
            return info.binary.getModuleName(io, address);
        }

        pub fn getModuleSlide(info: *SelfInfo, io: Io, address: usize) Error!usize {
            return info.binary.getModuleSlide(io, address);
        }
    };
} else struct {};

var log_err_count: usize = 0;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);
var fba_buffer: [8192]u8 = undefined;
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
var stdin_reader: Io.File.Reader = undefined;
var stdout_writer: Io.File.Writer = undefined;
const runner_threaded_io: Io = Io.Threaded.global_single_threaded.io();

/// Which shard this process is, and the tests it runs: indexes into
/// `builtin.test_functions`, in the order it runs them. Set once in `main`,
/// before any test.
var shard: shard_mod.Shard = .whole;
var selection: []const u32 = &.{};
/// The environment every test sees (`std.testing.environ`, and the one each
/// test's `std.testing.io` hands a child it spawns).
var test_environ: std.process.Environ = undefined;
/// Where `--times` appends, and how far it has written.
var times_file: ?Io.File = null;
var times_offset: u64 = 0;
/// Where `--times` puts each test's cost (`recordUsage`), and how far it has written.
var usage_file: ?Io.File = null;
var usage_offset: u64 = 0;
/// How long after its first test started this process still starts one, and when
/// that was. The tests `--own` names, the first `own_count` of `selection`, have a
/// time of their own (`--own-seconds`), and the others' (`--seconds`) begins after it.
const StartTime = struct {
    within_ns: ?u64 = null,
    first: ?Io.Clock.Timestamp = null,
};
var own_time: StartTime = .{};
var others_time: StartTime = .{};
var own_count: usize = 0;
/// This shard's tests that `--leave` leaves out.
var elsewhere: []const u32 = &.{};
/// When this process began its tests, and what it had spent by then.
var process_started: Io.Clock.Timestamp = undefined;
var process_usage: usage.Sample = .{};

/// Keep in sync with logic in `std.Build.addRunArtifact` which decides whether
/// the test runner will communicate with the build runner via `std.zig.Server`.
const need_simple = switch (builtin.zig_backend) {
    .stage2_aarch64,
    .stage2_loongarch,
    .stage2_powerpc,
    .stage2_riscv64,
    => true,
    else => false,
};

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();

    if (builtin.cpu.arch.isSpirV()) {
        // SPIR-V needs an special test-runner
        return;
    }

    if (need_simple) {
        return mainSimple() catch |err| panic("test failure: {t}", .{err});
    }

    if (builtin.os.tag == .windows) strays.close();

    const args = init.args.toSlice(fba.allocator()) catch |err| panic("unable to parse command line args: {t}", .{err});

    var listen = false;
    var opt_cache_dir: ?[]const u8 = null;
    var weights_path: ?[]const u8 = null;
    var first_path: ?[]const u8 = null;
    var own_path: ?[]const u8 = null;
    var world_path: ?[]const u8 = null;
    var times_path: ?[]const u8 = null;
    var words_path: ?[]const u8 = null;
    var left_path: ?[]const u8 = null;
    var leave_path: ?[]const u8 = null;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch
                @panic("unable to parse --seed command line argument");
        } else if (std.mem.startsWith(u8, arg, "--cache-dir")) {
            opt_cache_dir = arg["--cache-dir=".len..];
        } else if (std.mem.startsWith(u8, arg, "--shard=")) {
            shard = shard_mod.Shard.parse(arg["--shard=".len..]) catch
                fatal("{s}: a shard is i/n, with i from 1 to n", .{arg});
        } else if (std.mem.startsWith(u8, arg, "--weights=")) {
            weights_path = arg["--weights=".len..];
        } else if (std.mem.startsWith(u8, arg, "--first=")) {
            first_path = arg["--first=".len..];
        } else if (std.mem.startsWith(u8, arg, "--own=")) {
            own_path = arg["--own=".len..];
        } else if (std.mem.startsWith(u8, arg, "--seconds=")) {
            const seconds = std.fmt.parseUnsigned(u32, arg["--seconds=".len..], 10) catch
                fatal("{s}: not a number of seconds", .{arg});
            others_time.within_ns = @as(u64, seconds) * std.time.ns_per_s;
        } else if (std.mem.startsWith(u8, arg, "--own-seconds=")) {
            const seconds = std.fmt.parseUnsigned(u32, arg["--own-seconds=".len..], 10) catch
                fatal("{s}: not a number of seconds", .{arg});
            own_time.within_ns = @as(u64, seconds) * std.time.ns_per_s;
        } else if (std.mem.startsWith(u8, arg, "--world=")) {
            world_path = arg["--world=".len..];
        } else if (std.mem.startsWith(u8, arg, "--times=")) {
            times_path = arg["--times=".len..];
        } else if (std.mem.startsWith(u8, arg, "--words=")) {
            words_path = arg["--words=".len..];
        } else if (std.mem.startsWith(u8, arg, "--left=")) {
            left_path = arg["--left=".len..];
        } else if (std.mem.startsWith(u8, arg, "--leave=")) {
            leave_path = arg["--leave=".len..];
        } else {
            panic("unrecognized command line argument: {s}", .{arg});
        }
    }

    if (builtin.fuzz) {
        const cache_dir = opt_cache_dir orelse @panic("missing --cache-dir=[path] argument");
        fuzz_abi.fuzzer_init(.fromSlice(cache_dir));
    }

    if (words_path) |path| return lookFor(path, left_path);
    selection = selectTests(weights_path, own_path, first_path);
    if (leave_path) |path| leaveOut(path);
    if (builtin.os.tag == .windows) leftovers.dieWithThisProcess();
    test_environ = if (world_path) |path| world.enter(init.environ, path) else init.environ;
    if (times_path) |path| openTimes(path);
    process_started = now();
    if (usage_file != null) process_usage = usage.sample();

    if (listen) {
        return mainServer(init) catch |err| panic("internal test runner failure: {t}", .{err});
    } else {
        return mainTerminal(init);
    }
}

/// `--words`: whether each word of the file `words_path` names is in the name of a test here. A filter compiles only the
/// tests whose names hold one, but every unnamed `test {}` block, so a run whose word is misspelt is green all the same.
fn lookFor(words_path: []const u8, left_path: ?[]const u8) void {
    const gpa = std.heap.page_allocator;
    var words = linesOf(gpa, "--words", words_path);
    defer words.deinit(gpa);
    var left: std.ArrayList(u8) = .empty;
    defer left.deinit(gpa);
    for (words.items) |word| {
        if (isInAName(word)) continue;
        left.print(gpa, "{s}\n", .{word}) catch @panic("OOM");
        if (left_path == null) std.debug.print("error: -Dtest-filter={s}: no test of this run has that in its name\n", .{word});
    }
    if (left_path) |path| return Io.Dir.cwd().writeFile(runner_threaded_io, .{ .sub_path = path, .data = left.items }) catch |err| fatal("--left={s}: {t}", .{ path, err });
    if (left.items.len == 0) return;
    std.debug.print("A name is the file's path in src/ and the words of the test, `nav.mesh_tests.test.a hill is walked over`. What names it: tools/graph tests <file or word>\n", .{});
    std.process.exit(1);
}

fn isInAName(word: []const u8) bool {
    for (builtin.test_functions) |test_fn| if (shard_mod.isNamed(test_fn.name) and std.mem.indexOf(u8, test_fn.name, word) != null) return true;
    return false;
}

/// This shard's tests: `shard.zig`'s split of the whole binary.
fn selectTests(weights_path: ?[]const u8, own_path: ?[]const u8, first_path: ?[]const u8) []const u32 {
    const gpa = std.heap.page_allocator;
    const test_fns = builtin.test_functions;
    const names = gpa.alloc([]const u8, test_fns.len) catch @panic("OOM");
    defer gpa.free(names);
    for (test_fns, names) |test_fn, *name| name.* = test_fn.name;

    // Lives as long as the process: the weights' names point into it.
    var weights: ?shard_mod.Weights = null;
    if (weights_path) |path| {
        const bytes = Io.Dir.cwd().readFileAlloc(runner_threaded_io, path, gpa, .limited(16 << 20)) catch |err|
            fatal("--weights={s}: {t}", .{ path, err });
        weights = shard_mod.Weights.parse(gpa, bytes) catch |err|
            fatal("--weights={s}: {t} (each line is <nanoseconds>, a tab, a test's name)", .{ path, err });
    }
    defer if (weights) |*list| list.deinit(gpa);
    var own = linesOf(gpa, "--own", own_path);
    defer own.deinit(gpa);
    var first = linesOf(gpa, "--first", first_path);
    defer first.deinit(gpa);
    const picked = shard_mod.select(gpa, names, shard, if (weights) |*list| list else null, .{ .own = own.items, .first = first.items }) catch @panic("OOM");
    for (picked) |index| {
        const own_one = for (own.items) |name| {
            if (std.mem.eql(u8, name, names[index])) break true;
        } else false;
        if (!own_one) break;
        own_count += 1;
    }
    return picked;
}

/// `--leave`: takes the tests the file `path` names out of `selection`. The shards are dealt before, so one process that
/// is given another list than the rest still runs the same share.
fn leaveOut(path: []const u8) void {
    const gpa = std.heap.page_allocator;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(gpa);
    var lines = linesOf(gpa, "--leave", path);
    defer lines.deinit(gpa);
    for (lines.items) |name| names.put(gpa, name, {}) catch @panic("OOM");
    var stay: std.ArrayList(u32) = .empty;
    var out: std.ArrayList(u32) = .empty;
    var own_stay: usize = 0;
    for (selection, 0..) |index, place| {
        if (names.contains(builtin.test_functions[index].name)) {
            out.append(gpa, index) catch @panic("OOM");
        } else {
            stay.append(gpa, index) catch @panic("OOM");
            if (place < own_count) own_stay += 1;
        }
    }
    selection = stay.items;
    elsewhere = out.items;
    own_count = own_stay;
}

/// The lines of the file `flag` names, none without one. They point into its
/// bytes, which live as long as the process.
fn linesOf(gpa: std.mem.Allocator, flag: []const u8, named: ?[]const u8) std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    const path = named orelse return list;
    const bytes = Io.Dir.cwd().readFileAlloc(runner_threaded_io, path, gpa, .limited(16 << 20)) catch |err|
        fatal("{s}={s}: {t}", .{ flag, path, err });
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| list.append(gpa, line) catch @panic("OOM");
    return list;
}

/// Whether the time to start the test at `place` of `selection` is over. The first
/// one always runs, however slow the machine is to get here.
fn timeIsUp(place: usize) bool {
    const time = if (place < own_count) &own_time else &others_time;
    const within = time.within_ns orelse return false;
    const since = time.first orelse {
        time.first = now();
        return false;
    };
    return elapsedSince(since) >= within;
}

fn openTimes(path: []const u8) void {
    if (std.fs.path.dirname(path)) |parent| Io.Dir.cwd().createDirPath(runner_threaded_io, parent) catch |err|
        fatal("--times={s}: {t}", .{ path, err });
    const file = Io.Dir.cwd().createFile(runner_threaded_io, path, .{ .truncate = false }) catch |err|
        fatal("--times={s}: {t}", .{ path, err });
    // A shard the build runner restarted after a crash adds to its first
    // process's lines.
    times_offset = file.length(runner_threaded_io) catch |err| fatal("--times={s}: {t}", .{ path, err });
    times_file = file;
    if (times_offset == 0) {
        recordLine("# of {d}\n", .{builtin.test_functions.len});
        for (elsewhere) |index| recordLine("# elsewhere {s}\n", .{builtin.test_functions[index].name});
    }

    var name_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const usage_path = std.fmt.bufPrint(&name_buffer, "{s}.cpu", .{path}) catch fatal("--times={s}: too long", .{path});
    const costs = Io.Dir.cwd().createFile(runner_threaded_io, usage_path, .{ .truncate = false }) catch |err|
        fatal("--times={s}: {t}", .{ usage_path, err });
    usage_offset = costs.length(runner_threaded_io) catch |err| fatal("--times={s}: {t}", .{ usage_path, err });
    usage_file = costs;
}

/// Names the test about to run (a `#` line, which weights skip), so a
/// process killed mid-test, as a CI time-out does, says which test it was in.
fn recordStart(name: []const u8) void {
    recordLine("# started {s}\n", .{name});
}

/// Names a test no time was left for (a `#` line too).
fn recordLeft(name: []const u8) void {
    recordLine("# left {s}\n", .{name});
}

/// Names a test that passed (a `#` line too): not one that was skipped, failed, leaked or logged an error.
fn recordPassed(name: []const u8) void {
    recordLine("# passed {s}\n", .{name});
}

fn recordLine(comptime format: []const u8, args: anytype) void {
    var line_buffer: [1024]u8 = undefined;
    appendTimes(std.fmt.bufPrint(&line_buffer, format, args) catch return);
}

fn recordTime(name: []const u8, nanoseconds: u64) void {
    var line_buffer: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, "{d}\t{s}\n", .{ nanoseconds, name }) catch return;
    appendTimes(line);
}

fn appendTimes(line: []const u8) void {
    const file = times_file orelse return;
    file.writePositionalAll(runner_threaded_io, line, times_offset) catch return;
    times_offset += line.len;
}

/// One line of `<times>.cpu`: `<wall ns>\t<cpu ns>\t<programs started>\t<cleanup
/// ns>\t<memory bytes>\t<peak bytes>\t<name>`. The CPU time is this process's
/// and every program's it started (`usage`); cleanup is what ending the test
/// took after it returned (closing its `io`, the allocator's leak check);
/// memory is what the process held once the test had ended, and peak the most
/// it had held by then (`memory`), so the test that raised it is the first
/// line with the new peak. A wall time far over the CPU time is a test that
/// waited: on a sleep, a GPU, a disk or another process.
fn recordUsage(name: []const u8, wall_ns: u64, before: usage.Sample, after: usage.Sample, cleanup_ns: u64, held: memory.Held) void {
    const file = usage_file orelse return;
    var line_buffer: [1100]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buffer, "{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{s}\n", .{
        wall_ns,
        after.cpu_ns -| before.cpu_ns,
        after.programs -| before.programs,
        cleanup_ns,
        held.now,
        held.peak,
        name,
    }) catch return;
    file.writePositionalAll(runner_threaded_io, line, usage_offset) catch return;
    usage_offset += line.len;
}

/// The last line of `<times>.cpu`: the whole process from its first test to
/// its exit, named `(process)`; its peak is the most the process held.
fn recordProcessUsage() void {
    if (usage_file == null) return;
    recordUsage("(process)", elapsedSince(process_started), process_usage, usage.sample(), 0, memory.read());
}

/// **What the process holds in memory**, in bytes. On Windows its committed
/// private bytes: what the machine's commit limit counts, and where a GPU that
/// runs on the CPU (WARP) keeps every texture and buffer, so a shard that
/// grows test after test, or one test that needs gigabytes, shows here before
/// an allocation fails. On Linux its resident bytes. 0 where neither can be
/// read.
const memory = struct {
    const Held = struct {
        /// What the process holds now.
        now: u64 = 0,
        /// The most it has held since it started.
        peak: u64 = 0,
    };

    /// The most any read has seen. Linux keeps the peak (`maxrss`) and the
    /// pages resident now in separate counters that can disagree by a few
    /// pages, so a peak taken from one read alone can fall from one line to
    /// the next.
    var highest: u64 = 0;

    /// What the process holds, its peak never under an earlier one. Called
    /// on the runner's own thread only.
    fn read() Held {
        var held = readCounters();
        highest = @max(highest, held.peak, held.now);
        held.peak = highest;
        return held;
    }

    fn readCounters() Held {
        switch (builtin.os.tag) {
            .windows => {
                var counters: std.os.windows.PROCESS.VM_COUNTERS = undefined;
                return switch (std.os.windows.ntdll.NtQueryInformationProcess(
                    std.os.windows.GetCurrentProcess(),
                    .VmCounters,
                    &counters,
                    @sizeOf(std.os.windows.PROCESS.VM_COUNTERS),
                    null,
                )) {
                    .SUCCESS => .{ .now = counters.PagefileUsage, .peak = counters.PeakPagefileUsage },
                    else => .{},
                };
            },
            .linux => {
                // `/proc/self/statm`: the size, then the resident pages. The
                // peak is `maxrss`, in kilobytes.
                const peak = @as(u64, @intCast(std.posix.getrusage(std.posix.rusage.SELF).maxrss)) * 1024;
                var buffer: [256]u8 = undefined;
                const text = Io.Dir.cwd().readFile(runner_threaded_io, "/proc/self/statm", &buffer) catch return .{ .peak = peak };
                var fields = std.mem.tokenizeScalar(u8, text, ' ');
                _ = fields.next() orelse return .{ .peak = peak };
                const pages = std.fmt.parseUnsigned(u64, fields.next() orelse return .{ .peak = peak }, 10) catch return .{ .peak = peak };
                const resident = pages * std.heap.pageSize();
                return .{ .now = resident, .peak = @max(peak, resident) };
            },
            else => return .{},
        }
    }
};

/// **What the process has spent so far**: CPU time, user and kernel, of this
/// process and of every program it started, and how many it started. On
/// Windows it is the job's (`leftovers`), which counts a program that has
/// ended as well; elsewhere `getrusage` of this process and of its children
/// that have been waited for, with no count of programs.
const usage = struct {
    const Sample = struct { cpu_ns: u64 = 0, programs: u64 = 0 };

    const JobObjectBasicAccountingInformation: i32 = 1;
    const Accounting = extern struct {
        total_user_time: i64 = 0,
        total_kernel_time: i64 = 0,
        this_period_total_user_time: i64 = 0,
        this_period_total_kernel_time: i64 = 0,
        total_page_fault_count: u32 = 0,
        total_processes: u32 = 0,
        active_processes: u32 = 0,
        total_terminated_processes: u32 = 0,
    };
    comptime {
        std.debug.assert(@sizeOf(Accounting) == 48);
    }
    extern "kernel32" fn GetProcessTimes(
        process: std.os.windows.HANDLE,
        creation: *i64,
        exit: *i64,
        kernel: *i64,
        user: *i64,
    ) callconv(.winapi) i32;

    fn sample() Sample {
        switch (builtin.os.tag) {
            .windows => {
                if (leftovers.job) |job| {
                    var info: Accounting = .{};
                    if (leftovers.QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &info, @sizeOf(Accounting), null) != 0)
                        return .{
                            .cpu_ns = @intCast((info.total_user_time + info.total_kernel_time) * 100),
                            // Less this process itself.
                            .programs = info.total_processes -| 1,
                        };
                }
                var creation: i64 = 0;
                var exit: i64 = 0;
                var kernel: i64 = 0;
                var user: i64 = 0;
                if (GetProcessTimes(std.os.windows.GetCurrentProcess(), &creation, &exit, &kernel, &user) == 0) return .{};
                return .{ .cpu_ns = @intCast((kernel + user) * 100) };
            },
            .linux, .macos => {
                const own = std.posix.getrusage(std.posix.rusage.SELF);
                const children = std.posix.getrusage(std.posix.rusage.CHILDREN);
                return .{ .cpu_ns = timeNs(own.utime) + timeNs(own.stime) + timeNs(children.utime) + timeNs(children.stime) };
            },
            else => return .{},
        }
    }

    fn timeNs(time: std.posix.timeval) u64 {
        return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.usec)) * std.time.ns_per_us;
    }
};

fn now() Io.Clock.Timestamp {
    return .now(runner_threaded_io, .awake);
}

fn elapsedSince(start: Io.Clock.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(now()).raw.nanoseconds));
}

/// **A shard lets go of another shard's pipes** (Windows). zig build starts a
/// binary's shards side by side from several threads, and the pinned std makes
/// a child's ends of its pipes inheritable before it starts that child, with
/// nothing to keep another start out of that moment. Windows gives a new
/// process every inheritable handle of its parent, so a shard started then
/// holds another shard's output open, and zig build reads that output until
/// this shard ends too: past a minute it failed the other shard ("test runner
/// failed to respond") though every test of it had passed. Before anything
/// else the runner closes each inheritable pipe it was given that is not its
/// own standard input, output or error, nor a progress pipe it was named.
/// This guards a race of the pinned std only: Zig's master now serializes
/// its Windows spawns with a lock (`process_spawn_mutex` in Io/Threaded.zig),
/// so the next Zig bump can drop it once runner_tests.zig's stray pipe test
/// passes without it.
const strays = struct {
    const OBJ_INHERIT: u32 = 0x2;
    const FILE_TYPE_PIPE: u32 = 3;

    /// `PROCESS_HANDLE_SNAPSHOT_INFORMATION` and its entries.
    const Snapshot = extern struct { count: usize, reserved: usize };
    const Entry = extern struct {
        handle: std.os.windows.HANDLE,
        handle_count: usize,
        pointer_count: usize,
        granted_access: u32,
        object_type: u32,
        attributes: u32,
        reserved: u32,
    };

    extern "kernel32" fn GetFileType(file: std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, value: [*]u16, size: u32) callconv(.winapi) u32;

    /// The handle table at the start: the process's own few dozen and what
    /// it inherited.
    var table: [64 * 1024]u8 align(@alignOf(Entry)) = undefined;

    /// Best effort: a table too big for `table` leaves every handle as it was.
    fn close() void {
        const windows = std.os.windows;
        var returned: u32 = 0;
        const status = windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .HandleInformation, &table, table.len, &returned);
        if (status != .SUCCESS) return;
        const snapshot: *const Snapshot = @ptrCast(&table);
        const room = (table.len - @sizeOf(Snapshot)) / @sizeOf(Entry);
        const entries: [*]const Entry = @ptrCast(@alignCast(&table[@sizeOf(Snapshot)]));
        const own = windows.peb().ProcessParameters;
        const progress = progressPipe();
        for (entries[0..@min(snapshot.count, room)]) |entry| {
            const handle = entry.handle;
            if (entry.attributes & OBJ_INHERIT == 0) continue;
            if (handle == own.hStdInput or handle == own.hStdOutput or handle == own.hStdError) continue;
            if (progress == @intFromPtr(handle)) continue;
            if (GetFileType(handle) != FILE_TYPE_PIPE) continue;
            // A handle protected from closing stays: nothing to say about it.
            _ = windows.ntdll.NtClose(handle);
        }
    }

    /// The handle `ZIG_PROGRESS` names (std.Progress writes to it), or 0.
    fn progressPipe() usize {
        var value: [32]u16 = undefined;
        const length = GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("ZIG_PROGRESS"), &value, value.len);
        if (length == 0 or length > 19) return 0;
        var number: usize = 0;
        for (value[0..length]) |unit| {
            if (unit < '0' or unit > '9') return 0;
            number = number * 10 + (unit - '0');
        }
        return number;
    }
};

/// **What a test leaves running dies with the runner** (Windows). A program a
/// test starts inherits every inheritable handle of this process (std spawns
/// with `bInheritHandles`), the build runner's pipes among them, and the build
/// runner reads those until every holder has closed them, so one left running
/// past this process's exit keeps a shard's output open, and zig build gives
/// up on it after a minute ("test runner failed to respond"). This process and all it
/// starts go in a job that is killed when its one handle, held here, closes at
/// exit. POSIX spawns pass only the three standard descriptors, which a test's
/// program gets from its own options.
const leftovers = struct {
    const JobObjectExtendedLimitInformation: i32 = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;

    const BasicLimits = extern struct {
        per_process_user_time_limit: i64 = 0,
        per_job_user_time_limit: i64 = 0,
        limit_flags: u32 = 0,
        minimum_working_set_size: usize = 0,
        maximum_working_set_size: usize = 0,
        active_process_limit: u32 = 0,
        affinity: usize = 0,
        priority_class: u32 = 0,
        scheduling_class: u32 = 0,
    };
    const ExtendedLimits = extern struct {
        basic: BasicLimits = .{},
        io_counters: [6]u64 = @splat(0),
        process_memory_limit: usize = 0,
        job_memory_limit: usize = 0,
        peak_process_memory_used: usize = 0,
        peak_job_memory_used: usize = 0,
    };
    comptime {
        if (@sizeOf(usize) == 8) std.debug.assert(@sizeOf(ExtendedLimits) == 144);
    }

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: std.os.windows.HANDLE, class: i32, info: *const anyopaque, length: u32) callconv(.winapi) i32;
    extern "kernel32" fn AssignProcessToJobObject(job: std.os.windows.HANDLE, process: std.os.windows.HANDLE) callconv(.winapi) i32;

    /// The job this process is in, once `dieWithThisProcess` made it.
    var job: ?std.os.windows.HANDLE = null;

    /// Best effort: without a job (one the runner is in forbids it) the
    /// tests run as before.
    fn dieWithThisProcess() void {
        // Not inheritable, and never closed: the process's exit closes it.
        const made = CreateJobObjectW(null, null) orelse return;
        var limits: ExtendedLimits = .{};
        limits.basic.limit_flags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(made, JobObjectExtendedLimitInformation, &limits, @sizeOf(ExtendedLimits)) == 0) return;
        if (AssignProcessToJobObject(made, std.os.windows.GetCurrentProcess()) == 0) return;
        job = made;
    }

    const JobObjectBasicProcessIdList: i32 = 3;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const ProcessIds = extern struct {
        assigned: u32 = 0,
        listed: u32 = 0,
        ids: [64]usize = @splat(0),
    };
    extern "kernel32" fn QueryInformationJobObject(job: ?std.os.windows.HANDLE, class: i32, info: *anyopaque, length: u32, returned: ?*u32) callconv(.winapi) i32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: i32, id: u32) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn QueryFullProcessImageNameW(process: std.os.windows.HANDLE, flags: u32, name: [*]u16, size: *u32) callconv(.winapi) i32;

    /// Writes the programs in this process's job other than itself, as
    /// ` name (id)`, and answers how many there are.
    fn list(out: *std.Io.Writer) usize {
        const held = job orelse return 0;
        var ids: ProcessIds = .{};
        if (QueryInformationJobObject(held, JobObjectBasicProcessIdList, &ids, @sizeOf(ProcessIds), null) == 0) return 0;
        const own = std.os.windows.GetCurrentProcessId();
        var count: usize = 0;
        for (ids.ids[0..@min(ids.listed, ids.ids.len)]) |id| {
            if (id == own) continue;
            count += 1;
            var name_w: [260]u16 = undefined;
            var name_len: u32 = name_w.len;
            var name_buffer: [780]u8 = undefined;
            var name: []const u8 = "?";
            if (OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, @intCast(id))) |process| {
                defer std.os.windows.CloseHandle(process);
                if (QueryFullProcessImageNameW(process, 0, &name_w, &name_len) != 0) {
                    const len = std.unicode.wtf16LeToWtf8(&name_buffer, name_w[0..name_len]);
                    name = std.fs.path.basenameWindows(name_buffer[0..len]);
                }
            }
            out.print(" {s} ({d})", .{ name, id }) catch {};
        }
        if (ids.assigned > ids.listed) out.print(" and {d} more", .{ids.assigned - ids.listed}) catch {};
        return count + (ids.assigned -| ids.listed);
    }
};

/// **A shard that does not end says why** (Windows). After zig build says
/// `exit`, the runner names what its tests left running, and a watch says
/// every five seconds which step of ending it is in, so a shard zig build gives
/// up on ("test runner failed to respond") shows where it stopped.
const ending = struct {
    const Step = enum(u8) { leaving_world, exiting };
    var step: std.atomic.Value(Step) = .init(.leaving_world);

    extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
    extern "kernel32" fn WriteFile(file: std.os.windows.HANDLE, bytes: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) i32;

    fn begin() void {
        if (builtin.os.tag != .windows) return;
        var buffer: [2048]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        out.print("shard {d}/{d}: left running at the end:", .{ shard.number, shard.count }) catch {};
        if (leftovers.list(&out) == 0) return startWatch();
        out.writeAll("\n") catch {};
        say(out.buffered());
        startWatch();
    }

    fn startWatch() void {
        const thread = std.Thread.spawn(.{}, watch, .{}) catch return;
        thread.detach();
    }

    fn watch() void {
        var seconds: u32 = 0;
        while (true) {
            Sleep(5000);
            seconds += 5;
            var buffer: [2048]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            out.print("shard {d}/{d}: still {t} {d} s after zig build said exit; in its job:", .{ shard.number, shard.count, step.load(.acquire), seconds }) catch {};
            _ = leftovers.list(&out);
            out.writeAll("\n") catch {};
            say(out.buffered());
        }
    }

    /// Straight to the standard error handle: no lock another thread may hold.
    fn say(bytes: []const u8) void {
        const handle = std.os.windows.peb().ProcessParameters.hStdError;
        _ = WriteFile(handle, bytes.ptr, @intCast(bytes.len), null, null);
    }
};

/// A process's own world (`--world=<dir>`): the folders a test or a program it
/// starts might write to outside its own temporary directory, made in a new
/// folder of a random name under `<dir>` and named by the environment, so
/// processes running at once never share one, even two given the same `<dir>`
/// (the same shard of the same binary, built by two checkouts that share a
/// cache). It is removed when the process ends its run. Zig's global cache
/// stays where it was (a test that runs the Zig compiler would otherwise start
/// it cold).
const world = struct {
    /// The folder this process made; null without `--world`.
    var root: ?[]const u8 = null;

    /// Each variable and the folder under the world it names.
    const folders = [_]struct { []const u8, []const u8 }{
        .{ "TMPDIR", "tmp" },
        .{ "TMP", "tmp" },
        .{ "TEMP", "tmp" },
        .{ "HOME", "home" },
        .{ "USERPROFILE", "home" },
        .{ "APPDATA", "appdata" },
        .{ "LOCALAPPDATA", "localappdata" },
        .{ "XDG_CONFIG_HOME", "config" },
        .{ "XDG_DATA_HOME", "data" },
        .{ "XDG_CACHE_HOME", "cache" },
        .{ "XDG_STATE_HOME", "state" },
    };

    /// The editor's settings files, when a variable names one. A test build
    /// writes none of them unless the variable says where, so one coming in
    /// from the shell would have every test of the shard share that file. With
    /// them where a coding agent keeps its own: a test's stand-in says who it is.
    const dropped = [_][]const u8{
        "ZIGAME_TRUSTED_PROJECTS",
        "ZIGAME_PERMISSIONS",
        "ZIGAME_EDITOR_SETTINGS",
        "ZIGAME_RECENT_PROJECTS",
        "ZIGAME_AGENT_ACCOUNTS",
        "CLAUDE_CONFIG_DIR",
        "CODEX_HOME",
    };

    /// Makes the world and sets the environment to it; returns the
    /// environment the tests get.
    fn enter(original: std.process.Environ, path: []const u8) std.process.Environ {
        // Lives as long as the process: libc and std keep pointing into it.
        const gpa = std.heap.page_allocator;
        const io = runner_threaded_io;
        var parent = Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| fatal("--world={s}: {t}", .{ path, err });
        defer parent.close(io);
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const folder_name = std.fmt.bytesToHex(random_bytes, .lower);
        var dir = parent.createDirPathOpen(io, &folder_name, .{}) catch |err| fatal("--world={s}: {t}", .{ path, err });
        defer dir.close(io);
        var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = dir.realPath(io, &root_buffer) catch |err| fatal("--world={s}: {t}", .{ path, err });
        const own = gpa.dupe(u8, root_buffer[0..root_len]) catch @panic("OOM");
        world.root = own;

        var map = original.createMap(gpa) catch @panic("OOM");
        if (std.zig.resolveGlobalCacheDir(gpa, &map)) |cache| {
            map.put("ZIG_GLOBAL_CACHE_DIR", cache) catch @panic("OOM");
        } else |_| {}
        for (folders) |folder| {
            dir.createDirPath(io, folder[1]) catch |err| fatal("--world={s}: {s}: {t}", .{ path, folder[1], err });
            const full = std.fs.path.join(gpa, &.{ own, folder[1] }) catch @panic("OOM");
            map.put(folder[0], full) catch @panic("OOM");
        }
        for (dropped) |name| _ = map.swapRemove(name);
        // The other shards load the machine, so a wall-clock budget cannot
        // hold: measured and printed, never failed on (docs/TESTING.md ->
        // "Guards"). A frame budget asserted under fifteen sibling shards failed
        // a play test on a machine where it passes alone.
        if (shard.count > 1) map.put("ZIGAME_BUSY", "1") catch @panic("OOM");

        if (builtin.os.tag == .windows) {
            // Windows reads the live block (the PEB) every time, and a child
            // inherits it: set the variables in place.
            setWindows(gpa, "ZIG_GLOBAL_CACHE_DIR", map.get("ZIG_GLOBAL_CACHE_DIR"));
            for (folders) |folder| setWindows(gpa, folder[0], map.get(folder[0]));
            for (dropped) |name| setWindows(gpa, name, null);
            if (map.get("ZIGAME_BUSY")) |value| setWindows(gpa, "ZIGAME_BUSY", value);
            return original;
        }
        const block = map.createPosixBlock(gpa, .{}) catch @panic("OOM");
        const environ: std.process.Environ = .{ .block = block };
        // libc's copy (C code, `getenv`, `processEnviron` in src/) and std's
        // process-wide `Io` (what `blocking_io.inheritProcessEnviron` copies).
        if (builtin.link_libc) std.c.environ = @ptrCast(@constCast(block.slice.ptr));
        if (std.Options.debug_threaded_io) |global| {
            global.environ = .{ .process_environ = environ };
            global.environ_initialized = environ.block.isEmpty();
        }
        return environ;
    }

    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;
    extern "c" fn _wputenv_s(name: [*:0]const u16, value: [*:0]const u16) c_int;

    fn setWindows(gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) void {
        const name_w = std.unicode.wtf8ToWtf16LeAllocZ(gpa, name) catch @panic("OOM");
        const value_w: ?[*:0]const u16 = if (value) |text| (std.unicode.wtf8ToWtf16LeAllocZ(gpa, text) catch @panic("OOM")).ptr else null;
        if (SetEnvironmentVariableW(name_w, value_w) == 0 and value != null) fatal("--world: could not set {s}", .{name});
        // The C runtime keeps its own copy, read by `getenv` (`std.c.getenv`
        // in src/, C code): an empty value removes the name there.
        if (builtin.link_libc and _wputenv_s(name_w, value_w orelse std.unicode.utf8ToUtf16LeStringLiteral("")) != 0)
            fatal("--world: could not set {s} in the C runtime", .{name});
    }

    /// Removes this process's world at the end of its run. A file a program
    /// it started still holds open keeps it (Windows): that one stays in the
    /// build's cache folder, where no other process looks.
    fn leave() void {
        const own = world.root orelse return;
        Io.Dir.cwd().deleteTree(runner_threaded_io, own) catch {};
    }
};

fn mainServer(init: std.process.Init.Minimal) !void {
    @disableInstrumentation();
    stdin_reader = .initStreaming(.stdin(), runner_threaded_io, &stdin_buffer);
    stdout_writer = .initStreaming(.stdout(), runner_threaded_io, &stdout_buffer);
    var server: std.zig.Server = .{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
    };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);

    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => {
                recordProcessUsage();
                ending.begin();
                world.leave();
                ending.step.store(.exiting, .release);
                return std.process.exit(0);
            },
            .query_test_metadata => {
                var sa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
                defer if (sa.deinit() != 0) @panic("internal test runner memory leak");
                const gpa = sa.allocator();

                var string_bytes: std.ArrayList(u8) = .empty;
                defer string_bytes.deinit(gpa);
                try string_bytes.append(gpa, 0); // Reserve 0 for null.

                // Only this shard's tests: the build runner's indexes count
                // within `selection`.
                const test_fns = builtin.test_functions;
                const names = try gpa.alloc(u32, selection.len);
                defer gpa.free(names);
                const expected_panic_msgs = try gpa.alloc(u32, selection.len);
                defer gpa.free(expected_panic_msgs);

                for (selection, names, expected_panic_msgs) |test_index, *name, *expected_panic_msg| {
                    const test_fn = test_fns[test_index];
                    name.* = @intCast(string_bytes.items.len);
                    try string_bytes.ensureUnusedCapacity(gpa, test_fn.name.len + 1);
                    string_bytes.appendSliceAssumeCapacity(test_fn.name);
                    string_bytes.appendAssumeCapacity(0);
                    expected_panic_msg.* = 0;
                }

                try server.serveTestMetadata(.{
                    .names = names,
                    .expected_panic_msgs = expected_panic_msgs,
                    .string_bytes = string_bytes.items,
                });
            },

            .run_test => {
                const index = try server.receiveBody_u32();
                if (index >= selection.len) panic("run_test {d}: this shard has {d} tests", .{ index, selection.len });
                const test_fn = builtin.test_functions[selection[index]];
                if (timeIsUp(index)) {
                    try server.serveStringMessage(.test_started, &.{});
                    recordLeft(test_fn.name);
                    try server.serveTestResults(.{
                        .index = index,
                        .flags = .{ .status = .skip, .fuzz = false, .log_err_count = 0, .leak_count = 0 },
                    });
                    continue;
                }
                testing.environ = test_environ;
                testing.allocator_instance = .init(std.heap.page_allocator, .{
                    .canary = 0xc3a701ba,
                    .check_write_after_free = true,
                });
                testing.io_instance = .init(testing.allocator, .{
                    .argv0 = .init(init.args),
                    .environ = test_environ,
                });
                log_err_count = 0;
                is_fuzz_test = false;

                // let the build server know we're starting the test now
                try server.serveStringMessage(.test_started, &.{});

                recordStart(test_fn.name);
                const before: usage.Sample = if (usage_file != null) usage.sample() else .{};
                const started = now();
                const TestResults = std.zig.Server.Message.TestResults;
                const status: TestResults.Status = if (test_fn.func()) |v| s: {
                    v;
                    break :s .pass;
                } else |err| switch (err) {
                    error.SkipZigTest => .skip,
                    else => s: {
                        if (@errorReturnTrace()) |trace| {
                            std.debug.dumpErrorReturnTrace(trace);
                        }
                        break :s .fail;
                    },
                };
                const wall_ns = elapsedSince(started);
                recordTime(test_fn.name, wall_ns);
                const ended = now();
                testing.io_instance.deinit();
                const leak_count = testing.allocator_instance.deinit();
                if (status == .pass and leak_count == 0 and log_err_count == 0) recordPassed(test_fn.name);
                if (usage_file != null) recordUsage(test_fn.name, wall_ns, before, usage.sample(), elapsedSince(ended), memory.read());
                try server.serveTestResults(.{
                    .index = index,
                    .flags = .{
                        .status = status,
                        .fuzz = is_fuzz_test,
                        .log_err_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "log_err_count"),
                            log_err_count,
                        ),
                        .leak_count = std.math.lossyCast(
                            @FieldType(TestResults.Flags, "leak_count"),
                            leak_count,
                        ),
                    },
                });
            },
            .start_fuzzing => {
                // This ensures that this code won't be analyzed and hence reference fuzzer symbols
                // since they are not present.
                if (!builtin.fuzz) unreachable;

                var gpa_instance: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
                defer if (gpa_instance.deinit() != 0) {
                    @panic("internal test runner memory leak");
                };
                const gpa = gpa_instance.allocator();
                var io_instance: Io.Threaded = .init(gpa, .{
                    .argv0 = .init(init.args),
                    .environ = init.environ,
                });
                defer io_instance.deinit();

                const mode: fuzz_abi.LimitKind = @fromBackingInt(@intCast(try server.receiveBody_u8()));
                const amount_or_instance = try server.receiveBody_u64();
                const main_instance = mode == .iterations or amount_or_instance == 0;

                if (main_instance) {
                    const coverage = fuzz_abi.fuzzer_coverage();
                    try server.serveCoverageIdMessage(
                        coverage.id,
                        coverage.runs,
                        coverage.unique,
                        coverage.seen,
                    );
                }

                const n_tests: u32 = try server.receiveBody_u32();
                const test_indexes = try gpa.alloc(u32, n_tests);
                defer gpa.free(test_indexes);
                fuzz_runner = .{
                    .indexes = test_indexes,
                    .server = &server,
                    .gpa = gpa,
                    .threaded_io = &io_instance,
                    .input_poller = undefined,
                };

                {
                    var large_name_buf: std.ArrayList(u8) = .empty;
                    defer large_name_buf.deinit(gpa);
                    for (test_indexes) |*i| {
                        const name_len = try server.receiveBody_u32();
                        const name = if (name_len <= server.in.buffer.len)
                            try server.in.take(name_len)
                        else large_name: {
                            try large_name_buf.resize(gpa, name_len);
                            try server.in.readSliceAll(large_name_buf.items);
                            break :large_name large_name_buf.items;
                        };

                        for (0.., builtin.test_functions) |test_i, test_fn| {
                            if (std.mem.eql(u8, name, test_fn.name)) {
                                i.* = @intCast(test_i);
                                break;
                            }
                        } else {
                            panic("fuzz test {s} no longer exists", .{name});
                        }

                        if (main_instance) {
                            const relocated_entry_addr = @intFromPtr(builtin.test_functions[i.*].func);
                            const entry_addr = fuzz_abi.fuzzer_unslide_address(relocated_entry_addr);
                            try server.serveU64Message(.fuzz_start_addr, entry_addr);
                        }
                    }
                }

                fuzz_abi.fuzzer_main(n_tests, testing.random_seed, mode, amount_or_instance);

                assert(mode != .forever);
                std.process.exit(0);
            },

            else => {
                std.debug.print("unsupported message: {x}\n", .{@backingInt(hdr.tag)});
                std.process.exit(1);
            },
        }
    }
}

fn mainTerminal(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    if (builtin.fuzz) @panic("fuzz test requires server");

    const test_fn_list = builtin.test_functions;
    const sharded = shard.count > 1;
    var ok_count: usize = 0;
    var skip_count: usize = 0;
    var fail_count: usize = 0;
    var fuzz_count: usize = 0;
    const root_node = if (builtin.fuzz) std.Progress.Node.none else std.Progress.start(runner_threaded_io, .{
        .root_name = "Test",
        .estimated_total_items = selection.len,
    });
    const have_tty = Io.File.stderr().isTty(runner_threaded_io) catch unreachable;
    if (sharded) std.debug.print("shard {d}/{d}: {d} of {d} tests\n", .{ shard.number, shard.count, selection.len, test_fn_list.len });

    var leaks: usize = 0;
    var left_count: usize = 0;
    for (selection, 0..) |test_index, place| {
        const test_fn = test_fn_list[test_index];
        if (timeIsUp(place)) {
            recordLeft(test_fn.name);
            left_count += 1;
            continue;
        }
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = test_environ,
        });
        var passed = false;
        const errors_before = log_err_count;
        defer {
            testing.io_instance.deinit();
            if (testing.allocator_instance.deinit() != 0) leaks += 1 else if (passed and log_err_count == errors_before) recordPassed(test_fn.name);
        }
        testing.log_level = .warn;
        testing.environ = test_environ;

        const test_node = root_node.start(test_fn.name, 0);
        if (!have_tty) {
            std.debug.print("{d}/{d} {s}...", .{ place + 1, selection.len, test_fn.name });
        }
        is_fuzz_test = false;
        recordStart(test_fn.name);
        const before: usage.Sample = if (usage_file != null) usage.sample() else .{};
        const started = now();
        const outcome = test_fn.func();
        const wall_ns = elapsedSince(started);
        recordTime(test_fn.name, wall_ns);
        // The cleanup runs in the `defer` above, after this line: 0 here.
        if (usage_file != null) recordUsage(test_fn.name, wall_ns, before, usage.sample(), 0, memory.read());
        if (outcome) |_| {
            passed = true;
            ok_count += 1;
            test_node.end();
            if (!have_tty) std.debug.print("OK\n", .{});
        } else |err| switch (err) {
            error.SkipZigTest => {
                skip_count += 1;
                if (have_tty) {
                    std.debug.print("{d}/{d} {s}...SKIP\n", .{ place + 1, selection.len, test_fn.name });
                } else {
                    std.debug.print("SKIP\n", .{});
                }
                test_node.end();
            },
            else => {
                fail_count += 1;
                if (have_tty) {
                    std.debug.print("{d}/{d} {s}...FAIL ({t})\n", .{
                        place + 1, selection.len, test_fn.name, err,
                    });
                } else {
                    std.debug.print("FAIL ({t})\n", .{err});
                }
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
                test_node.end();
            },
        }
        fuzz_count += @intFromBool(is_fuzz_test);
    }
    recordProcessUsage();
    root_node.end();
    world.leave();
    if (sharded) std.debug.print("shard {d}/{d}: ", .{ shard.number, shard.count });
    if (left_count > 0) std.debug.print("{d} tests had no time left: they did not run\n", .{left_count});
    skip_count += left_count;
    if (ok_count == selection.len) {
        std.debug.print("All {d} tests passed.\n", .{ok_count});
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ ok_count, skip_count, fail_count });
    }
    if (log_err_count != 0) {
        std.debug.print("{d} errors were logged.\n", .{log_err_count});
    }
    if (leaks != 0) {
        std.debug.print("{d} tests leaked memory.\n", .{leaks});
    }
    if (fuzz_count != 0) {
        std.debug.print("{d} fuzz tests found.\n", .{fuzz_count});
    }
    if (leaks != 0 or log_err_count != 0 or fail_count != 0) {
        std.process.exit(1);
    }
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print(
            "[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n",
            args,
        );
    }
}

/// Simpler main(), exercising fewer language features, so that
/// work-in-progress backends can handle it.
pub fn mainSimple() anyerror!void {
    @disableInstrumentation();
    // is the backend capable of calling `Io.File.writeAll`?
    const enable_write = switch (builtin.zig_backend) {
        .stage2_aarch64, .stage2_riscv64 => true,
        else => false,
    };
    // is the backend capable of calling `Io.Writer.print`?
    const enable_print = switch (builtin.zig_backend) {
        .stage2_aarch64, .stage2_riscv64 => true,
        else => false,
    };

    testing.allocator_instance = .init(std.heap.page_allocator, .{});
    testing.io_instance = .init(testing.allocator, .{});

    var passed: u64 = 0;
    var skipped: u64 = 0;
    var failed: u64 = 0;

    // we don't want to bring in File and Writer if the backend doesn't support it
    const stdout = if (enable_write) Io.File.stdout() else {};

    for (builtin.test_functions) |test_fn| {
        if (enable_write) {
            stdout.writeStreamingAll(runner_threaded_io, test_fn.name) catch {};
            stdout.writeStreamingAll(runner_threaded_io, "... ") catch {};
        }
        if (test_fn.func()) |_| {
            if (enable_write) stdout.writeStreamingAll(runner_threaded_io, "PASS\n") catch {};
        } else |err| {
            if (err != error.SkipZigTest) {
                if (enable_write) stdout.writeStreamingAll(runner_threaded_io, "FAIL\n") catch {};
                failed += 1;
                if (!enable_write) return err;
                continue;
            }
            if (enable_write) stdout.writeStreamingAll(runner_threaded_io, "SKIP\n") catch {};
            skipped += 1;
            continue;
        }
        passed += 1;
    }
    if (enable_print) {
        var unbuffered_stdout_writer = stdout.writer(runner_threaded_io, &.{});
        unbuffered_stdout_writer.interface.print(
            "{} passed, {} skipped, {} failed\n",
            .{ passed, skipped, failed },
        ) catch {};
    }
    if (failed != 0) std.process.exit(1);
}

var is_fuzz_test: bool = undefined;
var fuzz_runner: if (builtin.fuzz) struct {
    indexes: []u32,
    server: *std.zig.Server,
    gpa: std.mem.Allocator,
    threaded_io: *Io.Threaded,
    input_poller: Io.Future(Io.Cancelable!void),

    comptime {
        assert(builtin.fuzz); // `fuzz_runner` was analyzed in non-fuzzing compilation
    }

    export fn runner_test_run(i: u32) void {
        @disableInstrumentation();

        fuzz_runner.server.serveU32Message(.fuzz_test_change, i) catch |e| switch (e) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };

        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        defer if (testing.allocator_instance.deinit() != 0) std.process.exit(1);
        is_fuzz_test = false;

        testing.io_instance = .init(testing.allocator, .{
            .argv0 = fuzz_runner.threaded_io.argv0,
            .environ = fuzz_runner.threaded_io.environ.process_environ,
        });
        defer testing.io_instance.deinit();

        builtin.test_functions[fuzz_runner.indexes[i]].func() catch |err| switch (err) {
            error.SkipZigTest => return,
            else => {
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
                std.debug.print("failed with error.{t}\n", .{err});
                std.process.exit(1);
            },
        };

        if (!is_fuzz_test) @panic("missed call to std.testing.fuzz");
        if (log_err_count != 0) @panic("error logs detected");
    }

    export fn runner_test_name(i: u32) fuzz_abi.Slice {
        @disableInstrumentation();
        return .fromSlice(builtin.test_functions[fuzz_runner.indexes[i]].name);
    }

    export fn runner_broadcast_input(test_i: u32, bytes_slice: fuzz_abi.Slice) void {
        @disableInstrumentation();
        const bytes = bytes_slice.toSlice();
        fuzz_runner.server.serveBroadcastFuzzInputMessage(test_i, bytes) catch |e| switch (e) {
            error.WriteFailed => panic("failed to write to stdout: {t}", .{stdout_writer.err.?}),
        };
    }

    export fn runner_start_input_poller() void {
        @disableInstrumentation();
        const io = fuzz_runner.threaded_io.io();
        const future = io.concurrent(inputPoller, .{}) catch |e| switch (e) {
            error.ConcurrencyUnavailable => @panic("failed to spawn concurrent fuzz input poller"),
        };
        fuzz_runner.input_poller = future;
    }

    export fn runner_stop_input_poller() void {
        @disableInstrumentation();
        const io = fuzz_runner.threaded_io.io();
        assert(fuzz_runner.input_poller.cancel(io) == error.Canceled);
    }

    export fn runner_futex_wait(ptr: *const u32, expected: u32) bool {
        @disableInstrumentation();
        const io = fuzz_runner.threaded_io.io();
        return io.futexWait(u32, ptr, expected) == error.Canceled;
    }

    export fn runner_futex_wake(ptr: *const u32, waiters: u32) void {
        @disableInstrumentation();
        const io = fuzz_runner.threaded_io.io();
        io.futexWake(u32, ptr, waiters);
    }

    fn inputPoller() Io.Cancelable!void {
        @disableInstrumentation();
        switch (inputPollerInner()) {
            error.Canceled => |e| return e,
            error.ReadFailed => {
                if (stdin_reader.err.? == error.Canceled) return error.Canceled;
                panic("failed to read from stdin: {t}", .{stdin_reader.err.?});
            },
            error.EndOfStream => @panic("unexpected end of stdin"),
        }
    }

    fn inputPollerInner() (Io.Cancelable || Io.Reader.Error) {
        @disableInstrumentation();
        const server = fuzz_runner.server;
        var large_bytes_list: std.ArrayList(u8) = .empty;
        defer large_bytes_list.deinit(fuzz_runner.gpa);
        while (true) {
            const hdr = try server.receiveMessage();
            if (hdr.tag != .new_fuzz_input) {
                panic("unexpected message: {x}\n", .{@backingInt(hdr.tag)});
            }
            const test_i = try server.receiveBody_u32();
            const input_len = hdr.bytes_len - 4;
            const bytes = if (input_len <= server.in.buffer.len)
                try server.in.take(input_len)
            else bytes: {
                large_bytes_list.resize(fuzz_runner.gpa, @intCast(input_len)) catch @panic("OOM");
                try server.in.readSliceAll(large_bytes_list.items);
                break :bytes large_bytes_list.items;
            };
            if (fuzz_abi.fuzzer_receive_input(test_i, .fromSlice(bytes))) {
                return error.Canceled;
            }
        }
    }
} else void = undefined;

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *std.testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    // Prevent this function from confusing the fuzzer by omitting its own code
    // coverage from being considered.
    @disableInstrumentation();

    // Some compiler backends are not capable of handling fuzz testing yet but
    // we still want CI test coverage enabled.
    if (need_simple) return;

    // Smoke test to ensure the test did not use conditional compilation to
    // contradict itself by making it not actually be a fuzz test when the test
    // is built in fuzz mode.
    is_fuzz_test = true;

    // Ensure no test failure occurred before starting fuzzing.
    if (log_err_count != 0) @panic("error logs detected");

    // libfuzzer is in a separate compilation unit so that its own code can be
    // excluded from code coverage instrumentation. It needs a function pointer
    // it can call for checking exactly one input. Inside this function we do
    // our standard unit test checks such as memory leaks, and interaction with
    // error logs.
    const global = struct {
        var ctx: @TypeOf(context) = undefined;

        fn test_one() callconv(.c) bool {
            @disableInstrumentation();
            testing.allocator_instance = .init(std.heap.page_allocator, .{
                .canary = 0xcacce5e0,
                .check_write_after_free = true,
            });
            defer if (testing.allocator_instance.deinit() != 0) std.process.exit(1);
            log_err_count = 0;
            testOne(ctx, @constCast(&testing.Smith{ .in = null })) catch |err| switch (err) {
                error.SkipZigTest => return true,
                else => {
                    const stderr = std.debug.lockStderr(&.{}).terminal();
                    p: {
                        if (@errorReturnTrace()) |trace| {
                            std.debug.writeErrorReturnTrace(trace, stderr) catch break :p;
                        }
                        stderr.writer.print("failed with error.{t}\n", .{err}) catch break :p;
                    }
                    std.process.exit(1);
                },
            };
            if (log_err_count != 0) {
                const stderr = std.debug.lockStderr(&.{}).terminal();
                stderr.writer.print("error logs detected\n", .{}) catch {};
                std.process.exit(1);
            }
            return false;
        }
    };

    if (builtin.fuzz) {
        // Preserve the calling test's allocator state
        const prev_allocator_state = testing.allocator_instance;
        defer testing.allocator_instance = prev_allocator_state;

        global.ctx = context;
        fuzz_abi.fuzzer_set_test(&global.test_one);
        for (options.corpus) |elem|
            fuzz_abi.fuzzer_new_input(.fromSlice(elem));
        fuzz_abi.fuzzer_start_test();
        return;
    }

    // When the unit test executable is not built in fuzz mode, only run the
    // provided corpus.
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }

    // In case there is no provided corpus, also use an empty
    // string as a smoke test.
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
