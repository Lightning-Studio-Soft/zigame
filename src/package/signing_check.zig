//! **The Test button**:
//! sign a scratch program with the
//! person's own setup, then check that signature the way the platform does —
//! `signtool verify /pa` on Windows, `codesign --verify --strict` on macOS —
//! so "is my signing set up right?" has an answer before a release depends
//! on it.
//!
//! It signs with exactly what a build signs with (`signing.Signer`, the same
//! argv, the same `.pfx` password handling, the same failure words) and then
//! throws the scratch program away. It never notarises: uploading a scratch
//! app to Apple takes minutes and proves nothing a build would not; when a
//! notary profile is set it asks `notarytool history` whether the profile
//! answers instead. Linux builds are never signed, so there it says so.
//!
//! One implementation behind three doors: the `test_signing` op (the
//! Settings page's Test button, `zigame signing test`, and the MCP tool of
//! the same name, which asks the person first — it uses their certificate).
const std = @import("std");
const builtin = @import("builtin");
const signing = @import("signing.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The platform a Test signs for: this computer's own.
pub const Platform = enum {
    windows,
    macos,
    /// Anything zigame does not sign on (Linux): nothing to test.
    other,

    /// This computer's.
    pub fn host() Platform {
        return switch (builtin.os.tag) {
            .windows => .windows,
            .macos => .macos,
            else => .other,
        };
    }
};

/// What a Test found.
pub const Outcome = enum {
    /// Signed, and the platform's own check accepted the signature.
    passed,
    /// Signed, and the platform's check refused it — typically a self-signed
    /// or test certificate this computer does not trust. Players' machines
    /// will not trust it either.
    untrusted,
    /// Signing (or the notary profile) did not work: `detail` holds the
    /// tool's own words, the password blanked.
    failed,
    /// No signing is set up for this computer's platform.
    not_set_up,
    /// This computer cannot sign what it would test (Linux; signtool off
    /// Windows; codesign off a Mac).
    not_here,
};

/// A Test's answer. Strings are owned by the arena `run` was given.
pub const Result = struct {
    /// "windows", "macos" or "other".
    platform: []const u8,
    outcome: Outcome,
    /// One sentence for the Settings page, the CLI and the agent.
    summary: []const u8,
    /// The verifier's (or the signing tool's) own words; may be empty.
    detail: []const u8 = "",
    /// The check that ran on the signed program, "" when none did.
    verified_with: []const u8 = "",
};

pub const Options = struct {
    /// The platform to sign for; null is this computer's (tests force one to
    /// drive the macOS path with fake tools).
    platform: ?Platform = null,
    /// Leave the scratch program in `scratch_dir` (a test inspects it).
    keep_scratch: bool = false,
};

/// The scratch program's name (`.exe` on Windows, a bundle on macOS).
pub const scratch_name = "zigame-signing-test";
/// What Windows shows as the scratch program's name (`signtool /d`).
pub const scratch_display_name = "zigame signing test";

/// Largest output kept from one verification.
const max_output = 1 << 20;

/// **Sign and verify a scratch program** in `scratch_dir` (created, and
/// deleted afterwards unless `options.keep_scratch`) with the setup `setup`
/// names. Only memory and an unwritable scratch folder are errors; every
/// signing problem is an `Outcome` with the words to act on.
pub fn run(arena: Allocator, io: std.Io, setup: signing.Setup, scratch_dir: []const u8, options: Options) !Result {
    const platform = options.platform orelse Platform.host();
    const platform_name = @tagName(platform);
    if (platform == .other) return .{
        .platform = platform_name,
        .outcome = .not_here,
        .summary = "This computer builds for Linux, and Linux builds are not code-signed (the updater's signed manifest guards them), so there is nothing to test here.",
    };

    var signer = try signing.Signer.init(arena, io, setup, null);
    defer signer.deinit();
    signer.notarize = false;
    if (signer.failure) |words| return .{
        .platform = platform_name,
        .outcome = .failed,
        .summary = "The signing setup on this computer cannot be used; fix it and test again.",
        .detail = try arena.dupe(u8, words),
    };
    const config: ?signing.Config = if (signer.loaded) |parsed| parsed.value else null;

    try Dir.cwd().createDirPath(io, scratch_dir);
    defer if (!options.keep_scratch) Dir.cwd().deleteTree(io, scratch_dir) catch {};

    return switch (platform) {
        .windows => testWindows(arena, io, &signer, if (config) |found| found.windows else null, scratch_dir),
        .macos => testMac(arena, io, &signer, if (config) |found| found.macos else null, scratch_dir),
        .other => unreachable,
    };
}

fn testWindows(arena: Allocator, io: std.Io, signer: *signing.Signer, windows: ?signing.Config.Windows, scratch_dir: []const u8) !Result {
    const settings = windows orelse return .{
        .platform = "windows",
        .outcome = .not_set_up,
        .summary = "No Windows signing is set up on this computer: name a certificate in your store (its thumbprint) or a .pfx file first.",
    };
    const program = try std.fs.path.join(arena, &.{ scratch_dir, scratch_name ++ ".exe" });
    try Dir.cwd().writeFile(io, .{ .sub_path = program, .data = &scratch_program });

    signer.signWindows(program, scratch_display_name) catch |err| switch (err) {
        error.SigningFailed => return .{
            .platform = "windows",
            .outcome = .failed,
            .summary = "Signing the scratch program failed; a build would fail the same way.",
            .detail = if (signer.takeFailure()) |words| try arena.dupe(u8, words) else "",
        },
        else => |other| return other,
    };
    if (unsignedNote(signer)) |note| return .{ .platform = "windows", .outcome = .not_here, .summary = try arena.dupe(u8, note) };

    const tool = (try signing.findTool(arena, io, settings.signtool, "signtool", &signer.environ)) orelse return .{
        .platform = "windows",
        .outcome = .failed,
        .summary = "Signed, but signtool could not be found again to verify it.",
    };
    const verified = try runQuiet(arena, io, &.{ tool, "verify", "/pa", program });
    if (verified.ok) return .{
        .platform = "windows",
        .outcome = .passed,
        .summary = "Signed a scratch program and Windows accepted the signature: builds on this computer will be signed.",
        .detail = verified.output,
        .verified_with = "signtool verify /pa",
    };
    return .{
        .platform = "windows",
        .outcome = if (verified.started) .untrusted else .failed,
        .summary = if (verified.started)
            try std.fmt.allocPrint(arena, "Signed, but Windows does not accept the signature: {s} Players' Windows will not either.", .{try gist(arena, verified.output)})
        else
            "Signed, but signtool verify could not be started.",
        .detail = verified.output,
        .verified_with = "signtool verify /pa",
    };
}

fn testMac(arena: Allocator, io: std.Io, signer: *signing.Signer, macos: ?signing.Config.MacOs, scratch_dir: []const u8) !Result {
    const settings = macos orelse return .{
        .platform = "macos",
        .outcome = .not_set_up,
        .summary = "No macOS signing is set up on this computer: name your Developer ID identity first.",
    };
    const app = try std.fs.path.join(arena, &.{ scratch_dir, scratch_name ++ ".app" });
    try writeScratchApp(arena, io, app);

    signer.signMacApp(app) catch |err| switch (err) {
        error.SigningFailed => return .{
            .platform = "macos",
            .outcome = .failed,
            .summary = "Signing the scratch app failed; a build would fail the same way.",
            .detail = if (signer.takeFailure()) |words| try arena.dupe(u8, words) else "",
        },
        else => |other| return other,
    };
    if (unsignedNote(signer)) |note| return .{ .platform = "macos", .outcome = .not_here, .summary = try arena.dupe(u8, note) };

    const codesign = (try signing.findTool(arena, io, settings.codesign, "codesign", &signer.environ)) orelse return .{
        .platform = "macos",
        .outcome = .failed,
        .summary = "Signed, but codesign could not be found again to verify it.",
    };
    const verified = try runQuiet(arena, io, &.{ codesign, "--verify", "--strict", "--verbose=2", app });
    if (!verified.ok) return .{
        .platform = "macos",
        .outcome = if (verified.started) .untrusted else .failed,
        .summary = if (verified.started)
            try std.fmt.allocPrint(arena, "Signed, but codesign does not accept the signature: {s}", .{try gist(arena, verified.output)})
        else
            "Signed, but codesign --verify could not be started.",
        .detail = verified.output,
        .verified_with = "codesign --verify --strict",
    };
    if (settings.notary_profile.len == 0) return .{
        .platform = "macos",
        .outcome = .passed,
        .summary = "Signed a scratch app and codesign accepted it. No notary profile is set, so Gatekeeper will still block a downloaded build.",
        .detail = verified.output,
        .verified_with = "codesign --verify --strict",
    };

    const xcrun = (try signing.findTool(arena, io, settings.xcrun, "xcrun", &signer.environ)) orelse return .{
        .platform = "macos",
        .outcome = .failed,
        .summary = "Signed, but xcrun was not found, so the notary profile cannot be checked: install Xcode's command line tools (xcode-select --install).",
        .verified_with = "codesign --verify --strict",
    };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ xcrun, "notarytool", "history", "--keychain-profile", settings.notary_profile });
    if (settings.notary_keychain.len > 0) try argv.appendSlice(arena, &.{ "--keychain", settings.notary_keychain });
    const history = try runQuiet(arena, io, argv.items);
    if (!history.ok) return .{
        .platform = "macos",
        .outcome = .failed,
        .summary = try std.fmt.allocPrint(arena, "Signed, but the notary profile \"{s}\" does not answer, so a build could not be notarised: {s}", .{ settings.notary_profile, try gist(arena, history.output) }),
        .detail = history.output,
        .verified_with = "codesign --verify --strict, notarytool history",
    };
    return .{
        .platform = "macos",
        .outcome = .passed,
        .summary = try std.fmt.allocPrint(arena, "Signed a scratch app, codesign accepted it, and the notary profile \"{s}\" answers: builds on this computer will be signed and notarised.", .{settings.notary_profile}),
        .detail = verified.output,
        .verified_with = "codesign --verify --strict, notarytool history",
    };
}

/// The note of an artefact the Signer passed over as not signable here
/// ("signtool runs on Windows only"), or null when it signed.
fn unsignedNote(signer: *const signing.Signer) ?[]const u8 {
    const entries = signer.report.entries.items;
    if (entries.len == 0) return null;
    const last = entries[entries.len - 1];
    return if (last.outcome == .unsigned) last.note else null;
}

/// A tool's exit and output (stdout then stderr, trimmed).
const Ran = struct {
    started: bool,
    ok: bool,
    output: []const u8,
};

fn runQuiet(arena: Allocator, io: std.Io, argv: []const []const u8) !Ran {
    const result = child_run.runUnheld(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(max_output),
    }) catch |err| return .{ .started = false, .ok = false, .output = try std.fmt.allocPrint(arena, "{s} could not be started ({s})", .{ std.fs.path.basename(argv[0]), @errorName(err) }) };
    const output = try std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .started = true, .ok = ok, .output = std.mem.trim(u8, output, " \r\n") };
}

/// **What a tool's output says went wrong**, in one line: from its first
/// `Error:` / `error:` to the end of that message — signtool wraps one
/// message over several indented lines ("…terminated in a root\n\tcertificate
/// which is not trusted…") — with the line breaks squeezed to spaces. The
/// first line that says anything when there is no such word. Allocates from
/// `arena`.
pub fn gist(arena: Allocator, text: []const u8) ![]const u8 {
    const start = std.mem.indexOf(u8, text, "Error:") orelse std.mem.indexOf(u8, text, "error:");
    const from = start orelse {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len > 0) return line;
        }
        return "";
    };
    // Back to the start of that line ("SignTool Error: …"), then on while the
    // lines that follow are indented continuations.
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..from], '\n')) |newline| newline + 1 else 0;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text[line_start..], '\n');
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!first and (line.len == 0 or (line[0] != ' ' and line[0] != '\t'))) break;
        const words = std.mem.trim(u8, line, " \t");
        if (words.len == 0) continue;
        if (!first) try out.append(arena, ' ');
        try out.appendSlice(arena, words);
        first = false;
    }
    return out.items;
}

/// **The scratch Windows program**: a 1 KB PE32+ image — the MZ stub, `PE\0\0`,
/// one `.text` section of `int3` — that signtool signs like any executable.
/// It is never run; Authenticode only needs a well-formed image to hash.
pub const scratch_program: [0x400]u8 = blk: {
    var bytes: [0x400]u8 = @splat(0);
    bytes[0] = 'M';
    bytes[1] = 'Z';
    const pe: usize = 0x40;
    std.mem.writeInt(u32, bytes[0x3C..0x40], pe, .little);
    bytes[pe..][0..4].* = "PE\x00\x00".*;
    const coff = pe + 4;
    std.mem.writeInt(u16, bytes[coff + 0 ..][0..2], 0x8664, .little); // x86-64
    std.mem.writeInt(u16, bytes[coff + 2 ..][0..2], 1, .little); // one section
    std.mem.writeInt(u16, bytes[coff + 16 ..][0..2], 240, .little); // optional header size
    std.mem.writeInt(u16, bytes[coff + 18 ..][0..2], 0x22, .little); // executable, large address aware
    const optional = coff + 20;
    std.mem.writeInt(u16, bytes[optional + 0 ..][0..2], 0x20B, .little); // PE32+
    std.mem.writeInt(u32, bytes[optional + 32 ..][0..4], 0x1000, .little); // section alignment
    std.mem.writeInt(u32, bytes[optional + 36 ..][0..4], 0x200, .little); // file alignment
    std.mem.writeInt(u32, bytes[optional + 60 ..][0..4], 0x200, .little); // size of headers
    std.mem.writeInt(u32, bytes[optional + 108 ..][0..4], 16, .little); // data directories
    const section = optional + 240;
    bytes[section..][0..5].* = ".text".*;
    std.mem.writeInt(u32, bytes[section + 8 ..][0..4], 0x100, .little); // virtual size
    std.mem.writeInt(u32, bytes[section + 12 ..][0..4], 0x1000, .little); // virtual address
    std.mem.writeInt(u32, bytes[section + 16 ..][0..4], 0x200, .little); // raw size
    std.mem.writeInt(u32, bytes[section + 20 ..][0..4], 0x200, .little); // raw offset
    @memset(bytes[0x200..], 0xCC);
    break :blk bytes;
};

/// A minimal `.app` for codesign: `Contents/Info.plist` and one executable
/// (a copy of `/usr/bin/true` on a Mac, a placeholder elsewhere — only the
/// fake codesign of the tests ever sees that one).
fn writeScratchApp(arena: Allocator, io: std.Io, app: []const u8) !void {
    const macos_dir = try std.fs.path.join(arena, &.{ app, "Contents", "MacOS" });
    try Dir.cwd().createDirPath(io, macos_dir);
    const plist_path = try std.fs.path.join(arena, &.{ app, "Contents", "Info.plist" });
    try Dir.cwd().writeFile(io, .{ .sub_path = plist_path, .data = scratch_plist });
    const executable = try std.fs.path.join(arena, &.{ macos_dir, scratch_name });
    const program: []const u8 = if (builtin.os.tag == .macos)
        Dir.cwd().readFileAlloc(io, "/usr/bin/true", arena, .limited(16 << 20)) catch "#!/bin/sh\nexit 0\n"
    else
        "#!/bin/sh\nexit 0\n";
    try Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = program, .flags = .{ .permissions = .executable_file } });
}

const scratch_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>CFBundleExecutable</key><string>zigame-signing-test</string>
    \\  <key>CFBundleIdentifier</key><string>dev.zigame.signing-test</string>
    \\  <key>CFBundleName</key><string>zigame signing test</string>
    \\  <key>CFBundlePackageType</key><string>APPL</string>
    \\  <key>CFBundleVersion</key><string>1</string>
    \\</dict>
    \\</plist>
    \\
;

/// `run` as the JSON the `test_signing` op answers. Caller frees.
pub fn runJson(allocator: Allocator, io: std.Io, setup: signing.Setup, scratch_dir: []const u8, options: Options) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), io, setup, scratch_dir, options);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(result, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test {
    _ = @import("signing_check_tests.zig");
}
