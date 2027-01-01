//! **One wgpu device per test binary**, kept by a grep over `src/` run as a test.
//!
//! Every `HeadlessDevice.init` is a real driver-level Vulkan/D3D device. A suite
//! that opens enough of them crashes INSIDE THE VENDOR DLL (`nvoglv64.dll`, from
//! `wgpuAdapterRequestDevice`) long before any of the engine's own code runs —
//! and it takes a DIFFERENT, innocent test down each run, which reads exactly
//! like flaky editor code and is not. `gpu/headless.sharedDevice()` is the one
//! device the whole binary draws on, `editor/pane_test_harness.openShared` is
//! the pane harness's door onto it, and `gpu_test_helper.GpuTestDevice.shared`
//! is the compute tests'.
//!
//! Nothing in the type system stops the next test from writing `.init()` again,
//! and the failure it buys is a crash somewhere else, days later. So the rule is
//! enforced the way `editor/theme_accent_tests.zig` enforces the accent: as a
//! scan over the source, naming every offender with its file and line and what
//! to write instead.
//!
//! **What is allowed, and why it is a list rather than a hole.** Two tests own a
//! device on purpose — the ones whose SUBJECT is ownership (`HeadlessDevice`
//! taken and given back, `Harness.owns_device`), because nothing else in the
//! suite would notice if either stopped releasing. A third draws beside another
//! program's work, which takes a queue of its own. Each is one entry in
//! `allowed` with a reason, and the count is EXACT: a second owning site in that
//! file is a regression, and a vanished one is a fix the list has to record, or
//! the hole can be reopened for free.
//!
//! The rule itself, and what it cost when it was broken:
//! docs/TESTING.md.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");
const build_ui_paths = @import("ui_paths");

const allocator = std.testing.allocator;

/// Where `src/` is, derived from the one path the build hands the test binary
/// (`tests/ui/lint-baseline.json`), exactly as `editor/theme_accent_tests.zig`
/// derives `src/editor/`.
///
/// The build hands it RELATIVE to the build root, so climbing runs out of
/// components rather than reaching a drive letter — `orelse "."` is the build
/// root, which is the directory a test binary runs in.
const src_dir = blk: {
    const ui_dir = std.fs.path.dirname(build_ui_paths.baseline_file) orelse "."; // <root>/tests/ui
    const tests_dir = std.fs.path.dirname(ui_dir) orelse "."; // <root>/tests
    const root = std.fs.path.dirname(tests_dir) orelse "."; // <root>
    break :blk root ++ std.fs.path.sep_str ++ "src";
};

/// This file, which has to be able to write the forbidden spellings down or it
/// could not look for them.
const self_file = "shared_device_scan_tests.zig";

/// One way a test ends up owning a driver-level device.
pub const Kind = enum {
    /// `gpu/headless.zig`'s instance + adapter + device + queue.
    headless_device,
    /// `gpu/gpu_test_helper.zig`'s — the same four handles, another file.
    gpu_test_device,
    /// The pane harness's OWNING door (`open`, `Harness.init`), which calls
    /// `HeadlessDevice.init` itself.
    harness_open,

    /// What the offending line says.
    fn spelling(self: Kind) []const u8 {
        return switch (self) {
            .headless_device => "HeadlessDevice.init(",
            .gpu_test_device => "GpuTestDevice.init(",
            .harness_open => "the pane harness's owning open()",
        };
    }

    /// What it should have said instead.
    fn instead(self: Kind) []const u8 {
        return switch (self) {
            .headless_device => "headless.sharedDevice()",
            .gpu_test_device => "GpuTestDevice.shared()",
            .harness_open => "pane_test_harness.openShared()",
        };
    }
};

const Hits = std.EnumSet(Kind);

/// A test file that may own a device, and the reason it may.
const Exception = struct {
    /// The file's basename.
    file: []const u8,
    kind: Kind,
    /// EXACTLY this many owning sites in that file — no more, and no fewer.
    count: usize,
    /// Why this one is not the trap. Printed when the count is wrong, because
    /// the next person's question is "may I add another one".
    why: []const u8,
};

const allowed = [_]Exception{
    .{
        .file = "headless_tests.zig",
        .kind = .headless_device,
        .count = 1,
        .why = "the OWNING PATH is the subject: production takes it (`SessionRenderer.init` " ++
            "behind `zigame screenshot` and `zigame mcp`), and nothing else in the suite would " ++
            "notice if `HeadlessDevice.deinit` stopped releasing. One per binary is the budget.",
    },
    .{
        .file = "light_night_tests.zig",
        .kind = .headless_device,
        .count = 1,
        .why = "another program on the same card is the subject: an Apple M5 lost a number only beside one, " ++
            "and only a device of its own has a queue of its own. It is given back before the test ends.",
    },
    .{
        .file = "pane_test_harness_tests.zig",
        .kind = .harness_open,
        .count = 1,
        .why = "the same, for the harness's own door: `open` sets `owns_device` and `deinit` " ++
            "releases, and only a test that takes that path proves it still does.",
    },
};

/// The name a file imports `pane_test_harness.zig` under, or null when it does
/// not import it at all.
///
/// The alias matters because `Harness.init` is not a rare spelling:
/// `harness/test_runner_tests.zig` drives the play-test harness, which has the
/// same type name, no GPU anywhere near it, and is none of this rule's business.
fn harnessAlias(source: []const u8) ?[]const u8 {
    const import = "@import(\"pane_test_harness.zig\")";
    const at = std.mem.indexOf(u8, source, import) orelse return null;
    const head = source[0..at];
    const line_start = if (std.mem.lastIndexOfScalar(u8, head, '\n')) |newline| newline + 1 else 0;
    var line = std.mem.trim(u8, head[line_start..], " \t");
    if (!std.mem.startsWith(u8, line, "const ")) return null;
    line = line["const ".len..];
    const equals = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const name = std.mem.trim(u8, line[0..equals], " \t");
    return if (name.len == 0) null else name;
}

/// Whether `line` calls `receiver` ++ `method` (`harness_mod` ++ `.open(`).
fn callsMethod(line: []const u8, receiver: []const u8, method: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, line, index, receiver)) |at| {
        index = at + receiver.len;
        if (std.mem.startsWith(u8, line[index..], method)) return true;
    }
    return false;
}

/// Every owning site on one line. `alias` is what the file imports the pane
/// harness under, or null.
///
/// Each needle carries its `(`, so the PROSE that documents the rule — every
/// doc comment in `headless.zig`, `pane_test_harness.zig` and this file spells
/// `HeadlessDevice.init` — is not a violation of it.
fn hits(line: []const u8, alias: ?[]const u8) Hits {
    // ⚠ `EnumSet.initEmpty()` is gone on this Zig master: the empty set is the
    // declaration `.empty`, like every other unmanaged container.
    var found: Hits = .empty;
    if (std.mem.indexOf(u8, line, "HeadlessDevice.init(") != null) found.insert(.headless_device);
    if (std.mem.indexOf(u8, line, "GpuTestDevice.init(") != null) found.insert(.gpu_test_device);
    if (alias) |name| {
        if (callsMethod(line, name, ".open(")) found.insert(.harness_open);
        if (std.mem.indexOf(u8, line, "Harness.init(") != null) found.insert(.harness_open);
    }
    return found;
}

/// How many owning sites of `kind` the file's source holds.
fn countKind(source: []const u8, alias: ?[]const u8, kind: Kind) usize {
    var seen: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (hits(line, alias).contains(kind)) seen += 1;
    }
    return seen;
}

/// The allow-list entry for this file and kind, if there is one.
fn allowanceIndex(file: []const u8, kind: Kind) ?usize {
    for (allowed, 0..) |exception, index| {
        if (exception.kind == kind and std.mem.eql(u8, exception.file, file)) return index;
    }
    return null;
}

/// `src/`-relative, with forward slashes wherever this runs, so the printed
/// site is the same string on Windows and on Linux.
fn printPath(path: []const u8) void {
    var buffer: [512]u8 = undefined;
    if (path.len > buffer.len) {
        std.debug.print("src/{s}", .{path});
        return;
    }
    @memcpy(buffer[0..path.len], path);
    std.mem.replaceScalar(u8, buffer[0..path.len], '\\', '/');
    std.debug.print("src/{s}", .{buffer[0..path.len]});
}

/// Print every site of `kind` in one file, with the fix.
fn reportSites(path: []const u8, source: []const u8, alias: ?[]const u8, kind: Kind, budget: usize) void {
    var line_number: usize = 1;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| : (line_number += 1) {
        if (!hits(line, alias).contains(kind)) continue;
        printPath(path);
        std.debug.print(
            ":{d}: opens its own GPU device with `{s}` — use {s}\n",
            .{ line_number, kind.spelling(), kind.instead() },
        );
    }
    if (budget > 0) {
        std.debug.print("    ({d} of these is allow-listed in shared_device_scan_tests.zig)\n", .{budget});
    }
}

test "every test file draws on the shared GPU device" {
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, src_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read {s}: {s}\n", .{ src_dir, @errorName(err) });
        return err;
    };
    defer dir.close(std.testing.io);

    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);

    var offenders: usize = 0;
    var scanned: usize = 0;
    var used: [allowed.len]bool = @splat(false);
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        if (std.mem.eql(u8, entry.basename, self_file)) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        const alias = harnessAlias(source);
        for (std.enums.values(Kind)) |kind| {
            const seen = countKind(source, alias, kind);
            const index = allowanceIndex(entry.basename, kind);
            const budget = if (index) |at| allowed[at].count else 0;
            // The allow-listed site is still there. `seen` may be OVER
            // budget; that is what the per-line report below answers.
            if (index) |at| {
                if (seen >= budget) used[at] = true;
            }
            if (seen <= budget) continue;
            offenders += seen - budget;
            reportSites(entry.path, source, alias, kind, budget);
        }
    }

    // A green run that read nothing is not a green run.
    if (scanned < 100) {
        std.debug.print("only {d} test files scanned under {s}\n", .{ scanned, src_dir });
        return error.NothingScanned;
    }

    // …and an allow-list entry nobody uses is a hole standing open. The ratchet
    // only shrinks (docs/TESTING.md -> "The ratchet" says the same about the
    // lint baseline).
    for (allowed, used) |exception, satisfied| {
        if (satisfied) continue;
        std.debug.print(
            "{s}: the allow-list expects {d} x `{s}` and the file has fewer — delete the entry ({s})\n",
            .{ exception.file, exception.count, exception.kind.spelling(), exception.why },
        );
        offenders += 1;
    }

    try std.testing.expectEqual(@as(usize, 0), offenders);
}

test "the rule can say no: a synthetic owning site is caught" {
    const alias = "harness_mod";

    // Each of the three doors that takes a driver-level device…
    try std.testing.expect(hits("    var device = headless.HeadlessDevice.init() catch return;", null).contains(.headless_device));
    try std.testing.expect(hits("    var gpu = GpuTestDevice.init() catch |err| {", null).contains(.gpu_test_device));
    try std.testing.expect(hits("    var harness = try harness_mod.open(allocator, 400, 300);", alias).contains(.harness_open));
    // …including the harness's type used directly, however it was aliased.
    try std.testing.expect(hits("    var harness = try harness_mod.Harness.init(allocator, 400, 300);", alias).contains(.harness_open));
    try std.testing.expect(hits("    var harness = try Harness.init(allocator, 400, 300);", alias).contains(.harness_open));

    // …while the shared doors are innocent, all three of them.
    try std.testing.expectEqual(@as(usize, 0), hits("    const device = try headless.sharedDevice();", alias).count());
    try std.testing.expectEqual(@as(usize, 0), hits("    var gpu = try GpuTestDevice.shared();", alias).count());
    try std.testing.expectEqual(@as(usize, 0), hits("    var harness = try harness_mod.openShared(allocator, 400, 300);", alias).count());

    // A file that never imports the pane harness is never asked about `open` or
    // about a `Harness`: `harness/test_runner_tests.zig` drives the play-test
    // harness, same type name, no GPU in it anywhere.
    try std.testing.expectEqual(@as(usize, 0), hits("    var harness = try Harness.init();", null).count());
    try std.testing.expectEqual(@as(usize, 0), hits("    var harness = try harness_mod.open(allocator, 400, 300);", null).count());

    // And the prose that documents the rule does not break it: every needle
    // carries its opening parenthesis.
    try std.testing.expectEqual(@as(usize, 0), hits("//! every `HeadlessDevice.init` is a real driver-level device", null).count());
    try std.testing.expectEqual(@as(usize, 0), hits("/// `Harness.init`, or `error.SkipZigTest` on a machine with no GPU", alias).count());
}

test "the alias a file imports the pane harness under is what the rule follows" {
    try std.testing.expectEqualStrings(
        "harness_mod",
        harnessAlias("const std = @import(\"std\");\nconst harness_mod = @import(\"pane_test_harness.zig\");\n").?,
    );
    try std.testing.expectEqualStrings(
        "pane_harness",
        harnessAlias("const pane_harness = @import(\"pane_test_harness.zig\");\n").?,
    );
    try std.testing.expect(harnessAlias("const std = @import(\"std\");\n") == null);
    // A mention in prose is not an import.
    try std.testing.expect(harnessAlias("//! driven through `pane_test_harness.zig`\n") == null);
}

// ─── Two files the scan could see and the compiler could not ──────────────────
//
// **A `_tests.zig` nothing imports is not a test, it is a text file** — and the
// scan above is what noticed, because it reads the DISK while `zig build
// test:all` reads the module graph. Fourteen of the sites it found are in two
// files the suite has never compiled:
//
//   * `gpu/forward_pipeline_tests.zig` — imported by NO module root at all. Six
//     tests, six devices, never built. Naming it here compiles it for the first
//     time, and it does not: `PerspectiveCamera.init`, `Mesh.cube` and
//     `light.DirectionalLight` are all gone, and `Scene.init` takes an allocator
//     now. Reviving it is rewriting six tests against today's scene API — worth
//     doing, and a different job from this one.
//   * `procgen/gpu/gpu_integration_tests.zig` — imported only by
//     `procgen/gpu/mod.zig`'s own test block, which `engine.zig` never pulls in:
//     `refAllDecls` references a module's decls and NOT its tests (engine.zig
//     says exactly that where it names `gpu/hud.zig` by hand). Naming it here
//     aborts the process on a defect in the code it tests:
//     `sdf_compute.SdfEvaluator.init` calls a private `composeShader` that
//     **discards its argument and returns the prelude alone**, so every
//     `GpuTerrainGenerator` compiles a shader with no `sdf_distance` in it
//     ("no definition in scope for identifier: `sdf_distance`").
//
// Both files' device sites are converted, so whoever revives them starts on the
// shared device; the rule is enforced over what is on disk either way. The
// finding is docs/TESTING.md.
//
// ⚠ And `-Dtest-filter` cannot answer "does this file compile": a filtered
// build does not ANALYSE the tests it filters out. That is how far each file got
// under a filter: `forward_pipeline_tests`' census test RAN and is flat ("four
// ForwardPipeline cycles: 0 textures, 0 views, 0 buffers, 0 pipelines, flat"),
// while the procgen one aborted the process on the defect above and has never
// completed. Neither file's other tests were analysed at all.
