//! **Every `*_tests.zig` in the tree is IN this test binary** — the rule that
//! keeps a test file from quietly turning back into a text file.
//!
//! `std.testing.refAllDecls` references a module's decls and **not** its `test`
//! blocks, and a plain `@import` never pulls a file's tests in either. So a
//! `_tests.zig` that no test root names compiles nothing and runs nothing — and
//! looks exactly like a file full of passing tests. `zig build test:all` stays
//! green, the pass count goes up every week, and the file rots against the API
//! underneath it with no diagnostic anywhere.
//!
//! That is not hypothetical. `gpu/shared_device_scan_tests.zig` reads the DISK,
//! and in doing so it noticed two files the compiler had never seen
//! (2026-09-06): `gpu/forward_pipeline_tests.zig`, six tests against a scene API
//! that had moved out from under them, and `procgen/gpu/gpu_integration_tests.zig`,
//! eight over a shader `SdfEvaluator.init` never actually composed. This scan
//! is what found the rest of the hole: **the whole `procgen/` tree**, fourteen
//! files, in the build by no path at all.
//!
//! **The instrument is the binary itself.** `builtin.test_functions` is what the
//! compiler really built, name by name, so the question "did this file make it
//! in" has an exact answer at run time — no import-graph parsing, no
//! approximation of what `refAllDecls` reaches. This test walks `src/` on disk
//! (the same walk as the shared-device scan) and asks the binary for each file's
//! tests by name. A scan over the SOURCE and a scan over the MODULE GRAPH answer
//! different questions; the difference between them is where dead tests hide, so
//! this one asks the second question holding the first one's list.
//!
//! **Which binary.** This file needs the `ui_paths` build option to find the
//! source tree, so it is compiled into `zig build test:all` only — the widest
//! binary, and the only one where "every test file must be here" is true (the
//! core `zig build test` binary has no GPU or editor tier in it at all). ⚠ The
//! remaining hole is one tier down: a core-tier file that the ENGINE root reaches
//! and the CORE root does not still runs in `test:all` and silently not in the
//! fast `test`. Catching that needs a tier map per file, which nothing in the
//! tree has yet.
//!
//! **Under `-Dtest-filter` this test skips**, and that is the point rather than
//! a shortcut: a filtered build does not analyse — or even list — the tests it
//! filters out, so every file in the tree would read as dead. `build.zig` hands
//! the filter down in `test_build.filter` so the skip is a fact and not a guess.
//!
//! The rule and what it cost: docs/TESTING.md -> "A test file nobody imports".
const std = @import("std");
const folder_walk = @import("util/folder_walk.zig");
const builtin = @import("builtin");
const build_ui_paths = @import("ui_paths");
const test_build = @import("test_build");

const allocator = std.testing.allocator;

/// Where `src/` is, derived from the one path the build hands the test binary
/// (`tests/ui/lint-baseline.json`), exactly as `gpu/shared_device_scan_tests.zig`
/// and `editor/theme_accent_tests.zig` derive theirs.
const src_dir = blk: {
    const ui_dir = std.fs.path.dirname(build_ui_paths.baseline_file) orelse "."; // <root>/tests/ui
    const tests_dir = std.fs.path.dirname(ui_dir) orelse "."; // <root>/tests
    const root = std.fs.path.dirname(tests_dir) orelse "."; // <root>
    break :blk root ++ std.fs.path.sep_str ++ "src";
};

/// A test file that is on disk and legitimately not in this binary.
///
/// Every entry is a hole standing open, so each one says who closes it and
/// when. The list is a ratchet: an entry nobody uses fails this test, because a
/// file that came back into the build must take its exception with it.
const Exception = struct {
    /// `src/`-relative, forward slashes on every platform.
    path: []const u8,
    /// Why this file is not in `test:all`, and what would put it there.
    why: []const u8,
};

const allowed = [_]Exception{
    .{
        .path = "core_web_tests.zig",
        .why = "it is the `web-check` step's own root: it @imports the wasm artefact " ++
            "`zigame_core_wasm`, which only that step's module provides. Compiling it here " ++
            "could not work, and `zig build web-check` runs it on every build.",
    },
    .{
        .path = "web/wgpu_layout_tests.zig",
        .why = "it belongs to the browser's `wgpu` module (src/web/wgpu.zig), which this " ++
            "binary imports as the separate module `wgpu_web` — never as files, because a web " ++
            "build makes it the engine's `wgpu` — and a dependency module's tests are not " ++
            "compiled into a test binary. Its assertions are wasm32 layouts anyway: " ++
            "`node tools/web/check.mjs` compiles it FOR wasm32 and runs it in Node's WASI.",
    },
    .{
        .path = "core_wasi_tests.zig",
        .why = "it is the `web-test` step's own root (D28): the core tier's browser tests, " ++
            "compiled for wasm32-wasi with the web build's options (`web_build`) and run under " ++
            "Node's WASI by `zig build web-test`. Natively its files are already in this " ++
            "binary through core.zig; compiled here it would be the native build of a wasm root.",
    },
};

/// The fully qualified prefix every test in `path` carries.
///
/// A test's name is its file's path relative to the module root, `/` -> `.`,
/// minus the extension: `src/gpu/headless_tests.zig` -> `gpu.headless_tests`,
/// and its tests are `gpu.headless_tests.test.<name>` (a named test) or
/// `gpu.headless_tests.test_0` (an anonymous `test {}` block). Writing the
/// trailing separator into the prefix is what stops `foo_tests` from matching
/// `foo_tests_extra`.
fn qualifiedPrefix(buffer: []u8, path: []const u8) ![]const u8 {
    const stem = path[0 .. path.len - ".zig".len];
    if (stem.len + 1 > buffer.len) return error.PathTooLong;
    @memcpy(buffer[0..stem.len], stem);
    for (buffer[0..stem.len]) |*char| {
        if (char.* == '/' or char.* == '\\') char.* = '.';
    }
    buffer[stem.len] = '.';
    return buffer[0 .. stem.len + 1];
}

/// How many tests this binary holds whose name starts with `prefix`.
fn testsUnder(prefix: []const u8) usize {
    var found: usize = 0;
    for (builtin.test_functions) |test_fn| {
        if (std.mem.startsWith(u8, test_fn.name, prefix)) found += 1;
    }
    return found;
}

/// How many tests the FILE declares, read from its source: a `test` at the
/// start of a line, named (`test "..."`) or anonymous (`test {`).
fn declaredTests(source: []const u8) usize {
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "test ")) continue;
        const rest = line["test ".len..];
        if (rest.len == 0) continue;
        if (rest[0] == '"' or rest[0] == '{') found += 1;
    }
    return found;
}

/// `src/`-relative with forward slashes wherever this runs, so a printed site
/// is the same string on Windows and on Linux.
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

/// The allow-list entry for `path` (forward-slashed), if there is one.
fn allowanceIndex(path: []const u8) ?usize {
    var buffer: [512]u8 = undefined;
    if (path.len > buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    std.mem.replaceScalar(u8, buffer[0..path.len], '\\', '/');
    for (allowed, 0..) |exception, index| {
        if (std.mem.eql(u8, exception.path, buffer[0..path.len])) return index;
    }
    return null;
}

test "every test file in the tree is in this test binary" {
    if (test_build.filter) |needle| {
        std.debug.print(
            "a -Dtest-filter build ({s}) does not compile the tests it filters out, " ++
                "so it cannot answer this; run `zig build test:all` unfiltered\n",
            .{needle},
        );
        return error.SkipZigTest;
    }

    var dir = std.Io.Dir.cwd().openDir(std.testing.io, src_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read {s}: {s}\n", .{ src_dir, @errorName(err) });
        return err;
    };
    defer dir.close(std.testing.io);

    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);

    var dead: usize = 0;
    var scanned: usize = 0;
    var live_tests: usize = 0;
    var used: [allowed.len]bool = @splat(false);
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, "_tests.zig")) continue;
        scanned += 1;

        var prefix_buffer: [512]u8 = undefined;
        const prefix = try qualifiedPrefix(&prefix_buffer, entry.path);
        const in_binary = testsUnder(prefix);
        live_tests += in_binary;

        if (allowanceIndex(entry.path)) |index| {
            used[index] = true;
            if (in_binary == 0) continue;
            printPath(entry.path);
            std.debug.print(
                ": {d} tests are in the binary after all — delete its allow-list entry ({s})\n",
                .{ in_binary, allowed[index].why },
            );
            dead += 1;
            continue;
        }
        if (in_binary > 0) continue;

        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        const declared = declaredTests(source);
        dead += 1;
        printPath(entry.path);
        if (declared == 0) {
            std.debug.print(": no `test` in it at all — a `_tests.zig` with no tests\n", .{});
        } else {
            std.debug.print(
                ": {d} tests on disk, 0 in the binary — no test root imports it, so it has never" ++
                    " compiled. Name it from a module root's `test` block (src/engine.zig for the" ++
                    " GPU/editor tier, src/core.zig for the core tier), or give it an entry with a" ++
                    " reason in test_reachability_tests.zig\n",
                .{declared},
            );
        }
    }

    // A green run that read nothing is not a green run.
    if (scanned < 150) {
        std.debug.print("only {d} test files scanned under {s}\n", .{ scanned, src_dir });
        return error.NothingScanned;
    }

    // …and an allow-list entry nobody uses is a hole standing open. The ratchet
    // only shrinks (docs/TESTING.md -> "The ratchet" says the same about the
    // lint baseline).
    for (allowed, used) |exception, satisfied| {
        if (satisfied) continue;
        std.debug.print(
            "{s}: allow-listed but not on disk — delete the entry ({s})\n",
            .{ exception.path, exception.why },
        );
        dead += 1;
    }

    std.debug.print(
        "{d} test files on disk, {d} tests of theirs in this binary\n",
        .{ scanned, live_tests },
    );
    try std.testing.expectEqual(@as(usize, 0), dead);
}

test "the rule can say no: a file the binary has never heard of" {
    // The positive control is this very file: it is running, so its own tests
    // are in the binary under its own qualified prefix…
    var buffer: [512]u8 = undefined;
    const own = try qualifiedPrefix(&buffer, "test_reachability_tests.zig");
    try std.testing.expectEqualStrings("test_reachability_tests.", own);
    try std.testing.expect(testsUnder(own) >= 2);

    // …and the negative one is a file that does not exist. If `testsUnder`
    // answered yes to this, every green run above would be worthless.
    var absent_buffer: [512]u8 = undefined;
    const absent = try qualifiedPrefix(&absent_buffer, "gpu/no_such_file_tests.zig");
    try std.testing.expectEqualStrings("gpu.no_such_file_tests.", absent);
    try std.testing.expectEqual(@as(usize, 0), testsUnder(absent));

    // A prefix carries its separator, so one file's name is never another's
    // prefix (`foo_tests` must not answer for `foo_tests_extra`).
    var nested_buffer: [512]u8 = undefined;
    const nested = try qualifiedPrefix(&nested_buffer, "scene/camera/perspective_tests.zig");
    try std.testing.expectEqualStrings("scene.camera.perspective_tests.", nested);
    // A Windows walker hands back backslashes; the prefix is the same either way.
    var windows_buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        nested,
        try qualifiedPrefix(&windows_buffer, "scene\\camera\\perspective_tests.zig"),
    );
}

test "a file's declared tests are counted from its source" {
    try std.testing.expectEqual(@as(usize, 2), declaredTests(
        \\const std = @import("std");
        \\
        \\test "one" {}
        \\
        \\test {
        \\    _ = @import("other.zig");
        \\}
        \\
    ));
    // Prose about tests is not a test, and neither is a nested one.
    try std.testing.expectEqual(@as(usize, 0), declaredTests(
        \\/// test "not a test"
        \\//! test {
        \\    test "indented, so it is inside something else" {}
        \\
    ));
}
