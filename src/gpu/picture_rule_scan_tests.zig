//! **No test asks a GPU for an exact picture**, kept by a scan over `src/`
//! run as a test. A GPU may round the same frame differently from the next one,
//! so a picture is compared with another drawn in the same test
//! (`reference_picture.expectSame`) or with a recorded one at the measured
//! tolerance (`reference_picture.expect`). Three ways back to exact pictures are refused:
//!
//! - a picture's **hash** beside a stored number;
//! - the **adapter's name** deciding what a test expects, or that it skips;
//! - a recorded picture read **past `reference_picture`**, which is how a second
//!   tolerance or a second set would start.
//!
//! The simulation's digests are computed on the CPU and are exact by design
//! (docs/TESTING.md → "The state digest"): they live in files that open no GPU, and the
//! scan does not look there.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");
const build_ui_paths = @import("ui_paths");

const allocator = std.testing.allocator;

/// `src/`, from the lint baseline's path the build hands the binary (relative
/// to the build root, so `orelse "."` is the root: `shared_device_scan_tests`).
const src_dir = blk: {
    const ui_dir = std.fs.path.dirname(build_ui_paths.baseline_file) orelse ".";
    const tests_dir = std.fs.path.dirname(ui_dir) orelse ".";
    const root = std.fs.path.dirname(tests_dir) orelse ".";
    break :blk root ++ std.fs.path.sep_str ++ "src";
};

/// This file writes the forbidden spellings down, and the store is the one
/// place that may read a recorded picture.
const exempt = [_][]const u8{ "picture_rule_scan_tests.zig", "reference_picture.zig", "reference_picture_tests.zig" };

const Rule = enum {
    stored_hash,
    adapter_name,
    own_picture_path,

    fn advice(self: Rule) []const u8 {
        return switch (self) {
            .stored_hash => "a picture's hash is one GPU's: draw both sides here and compare them, or record the picture (reference_picture.expect)",
            .adapter_name => "the adapter's name must not choose what a test expects: hold every GPU to the same thing (the adapter's TYPE may be asked)",
            .own_picture_path => "read a recorded picture through reference_picture.expect, so there is one set and one tolerance",
        };
    }
};

const Offence = struct { rule: Rule, line: usize };

/// What in a file's code says its tests draw on a GPU.
const gpu_spellings = [_][]const u8{ "headless.", "sharedDevice", "openShared", "pane_test_harness", "GpuTestDevice", "ui_dump.Run" };

/// The first broken rule of `source`, or null. Comments don't count.
fn offence(source: []const u8) ?Offence {
    var draws = false;
    var asks_adapter = false;
    var finds_folder = false;
    var code_lines = codeLines(source);
    while (code_lines.next()) |line| {
        for (gpu_spellings) |spelling| draws = draws or contains(line.text, spelling);
        asks_adapter = asks_adapter or contains(line.text, "AdapterGetInfo");
        finds_folder = finds_folder or contains(line.text, "baseline_file");
    }
    code_lines = codeLines(source);
    while (code_lines.next()) |line| {
        if (draws and holdsHash(line.text)) return .{ .rule = .stored_hash, .line = line.number };
        if (contains(line.text, "describeAdapter(")) return .{ .rule = .adapter_name, .line = line.number };
        if (asks_adapter) for ([_][]const u8{ ".device.data", ".vendor.data", ".description.data", ".architecture.data", ".vendorID", ".deviceID" }) |field| {
            if (contains(line.text, field)) return .{ .rule = .adapter_name, .line = line.number };
        };
        if (finds_folder and contains(line.text, ".png\"")) return .{ .rule = .own_picture_path, .line = line.number };
    }
    return null;
}

const CodeLine = struct { text: []const u8, number: usize };

/// The lines of `source` that aren't comments, numbered from 1.
const CodeLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    number: usize = 0,

    fn next(self: *CodeLines) ?CodeLine {
        while (self.lines.next()) |line| {
            self.number += 1;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//")) continue;
            return .{ .text = line, .number = self.number };
        }
        return null;
    }
};

fn codeLines(source: []const u8) CodeLines {
    return .{ .lines = std.mem.splitScalar(u8, source, '\n') };
}

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

/// Whether the line holds a number only a hash is: more than the eight hex
/// digits of a colour or a small constant, not all ones or zeros.
fn holdsHash(line: []const u8) bool {
    var rest = line;
    while (std.mem.indexOf(u8, rest, "0x")) |at| {
        rest = rest[at + 2 ..];
        var digits: usize = 0;
        var varied = false;
        var first: u8 = 0;
        for (rest) |character| {
            if (character == '_') continue;
            if (!std.ascii.isHex(character)) break;
            if (digits == 0) first = character;
            varied = varied or character != first;
            digits += 1;
        }
        if (digits > 8 and varied) return true;
    }
    return false;
}

/// Whether a file holds tests, or helps some.
fn isTestFile(basename: []const u8, source: []const u8) bool {
    return contains(basename, "_test") or contains(basename, "fixture") or contains(source, "\ntest \"");
}

test "each rule can say no" {
    const hash = offence(
        \\const headless = @import("headless.zig");
        \\test "a picture" {
        \\    const device = try headless.sharedDevice();
        \\    // 0x1111222233334444 in a comment is nothing.
        \\    try expectEqual(@as(u64, 0x82ff86f49869ca05), std.hash.Wyhash.hash(0, pixels));
    ).?;
    try std.testing.expectEqual(Rule.stored_hash, hash.rule);
    try std.testing.expectEqual(@as(usize, 5), hash.line);
    // The old support file, word for word.
    const name = offence(
        \\pub fn onGoldenAdapter(device: *headless.HeadlessDevice) bool {
        \\    if (wgpu.wgpuAdapterGetInfo(device.adapter, &info) != wgpu.WGPUStatus_Success) return false;
        \\    return std.mem.eql(u8, info.device.data[0..info.device.length], golden_adapter);
    ).?;
    try std.testing.expectEqual(Rule.adapter_name, name.rule);
    try std.testing.expectEqual(Rule.adapter_name, offence("const gpu = headless.describeAdapter(device.adapter, &a, &b);").?.rule);
    try std.testing.expectEqual(Rule.own_picture_path, offence(
        \\const dir = std.fs.path.dirname(@import("ui_paths").baseline_file).?;
        \\const path = try std.fmt.bufPrint(&buffer, "{s}/gpu/{s}/shot.png", .{ dir, key });
    ).?.rule);
}

test "what stays allowed: two pictures of one test, a digest, a colour, the adapter's type" {
    for ([_][]const u8{
        // Two pictures made in the same test, by bytes or by their hashes.
        \\const device = try headless.sharedDevice();
        \\try std.testing.expectEqualSlices(u8, expected, shot);
        \\try expectEqual(std.hash.Wyhash.hash(0, expected), std.hash.Wyhash.hash(0, shot));
        ,
        // The simulation's digest, in a file that opens no GPU.
        \\try expectEqual(@as(u64, 0x82ff86f49869ca05), session.stateDigest());
        ,
        // A colour, and a sentinel.
        \\const device = try headless.sharedDevice();
        \\const red: u32 = 0xff3366ff;
        \\const none: u64 = 0xffff_ffff_ffff_ffff;
        ,
        // Whether the adapter is a software one, for a test that times it.
        \\if (wgpu.wgpuAdapterGetInfo(device.adapter, &info) != wgpu.WGPUStatus_Success) return false;
        \\return info.adapterType == wgpu.WGPUAdapterType_CPU;
        ,
        // Finding `src/` from the baseline's path.
        \\const ui_dir = std.fs.path.dirname(build_ui_paths.baseline_file) orelse ".";
        \\    // as `shell@1.75.png` shows
        ,
    }) |source| try std.testing.expectEqual(@as(?Offence, null), offence(source));
}

test "no test compares a picture with a stored hash, or asks which GPU it runs on to choose what to expect" {
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read {s}: {s}\n", .{ src_dir, @errorName(err) });
        return err;
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    files: while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        for (exempt) |name| if (std.mem.eql(u8, entry.basename, name)) continue :files;
        const source = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        if (!isTestFile(entry.basename, source)) continue;
        scanned += 1;
        const found = offence(source) orelse continue;
        offenders += 1;
        std.debug.print("src/{s}:{d}: {s}\n", .{ entry.path, found.line, found.rule.advice() });
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
