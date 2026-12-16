//! The Test button's implementation (`signing_check.zig` as
//! ruled on 2026-09-27): a scratch program signed with the person's setup and
//! verified the way the platform verifies it. Every tool is a fake that
//! records its argv (`signing_test_support.FakeTools`) — except the one test
//! that runs the REAL signtool with a self-signed certificate made in the
//! sandbox, which only runs when `ZIGAME_SIGNTOOL_TEST=1` (see its comment for
//! why). No test here reads the person's own `signing.json` or opens a
//! certificate store. Core tier.
const std = @import("std");
const builtin = @import("builtin");
const signing = @import("signing.zig");
const check = @import("signing_check.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const is_windows = builtin.os.tag == .windows;

const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";
const identity = "Developer ID Application: Jane Doe (TEAM123456)";

test "the Test signs a scratch program with the person's setup, then signtool verifies it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const config = try sandbox.windowsStore(&fakes, "signtool");
    const scratch = try sandbox.sub("scratch");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try check.run(arena_state.allocator(), io, .{ .source = .{ .file = config } }, scratch, .{ .platform = .windows });
    try expectEqual(check.Outcome.passed, result.outcome);
    try expectEqualStrings("windows", result.platform);
    try expectEqualStrings("signtool verify /pa", result.verified_with);
    try expect(std.mem.indexOf(u8, result.summary, "Windows accepted the signature") != null);

    // Signed exactly as a build signs (the same argv, the scratch program's
    // own name), then verified with the Authenticode policy.
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 2), calls.len);
    const signed = calls[0];
    try expectEqualStrings("signtool", signed[0]);
    try expectEqualStrings("sign", signed[1]);
    try expect(contains(signed, "/sha1"));
    try expect(contains(signed, thumbprint));
    try expect(contains(signed, check.scratch_display_name));
    try expect(std.mem.endsWith(u8, signed[signed.len - 1], check.scratch_name ++ ".exe"));
    const verified = calls[1];
    try expectEqualStrings("signtool", verified[0]);
    try expectEqualStrings("verify", verified[1]);
    try expectEqualStrings("/pa", verified[2]);
    try expectEqualStrings(signed[signed.len - 1], verified[3]);
    // The scratch program is gone afterwards.
    try expect(!exists(scratch));
}

test "a certificate this computer does not trust is signed and reported untrusted, in signtool's own words" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const config = try sandbox.windowsStore(&fakes, "untrusted");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try check.run(arena_state.allocator(), io, .{ .source = .{ .file = config } }, try sandbox.sub("scratch"), .{ .platform = .windows });
    try expectEqual(check.Outcome.untrusted, result.outcome);
    try expect(std.mem.indexOf(u8, result.summary, "not trusted by the trust provider") != null);
    try expect(std.mem.indexOf(u8, result.summary, "Players' Windows will not either") != null);
}

test "a signtool that refuses fails the Test with its own words, the password blanked, and verifies nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const failing = try fakes.path(allocator, "failing");
    defer allocator.free(failing);
    const pfx = try sandbox.sub("studio.pfx");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pfx, .data = "not a real certificate" });
    const config = try sandbox.save("{\"windows\":{\"pfx\":\"@PFX@\",\"pfx_password_env\":\"ZIGAME_TEST_PFX_PASSWORD\",\"signtool\":\"@TOOL@\"}}", pfx, failing);

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("ZIGAME_TEST_PFX_PASSWORD", "hunter2-secret");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try check.run(arena_state.allocator(), io, .{ .source = .{ .file = config }, .environ = &environ }, try sandbox.sub("scratch"), .{ .platform = .windows });
    try expectEqual(check.Outcome.failed, result.outcome);
    try expect(std.mem.indexOf(u8, result.detail, "No certificates were found") != null);
    try expect(std.mem.indexOf(u8, result.detail, "********") != null);
    try expect(std.mem.indexOf(u8, result.detail, "hunter2-secret") == null);
    try expect(std.mem.indexOf(u8, result.summary, "hunter2-secret") == null);

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 1), calls.len);
}

test "nothing set up, a broken setup and a Linux computer each answer what to do" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const missing = try sandbox.sub("no-such-signing.json");
    const unset = try check.run(arena, io, .{ .source = .{ .file = missing } }, try sandbox.sub("scratch"), .{ .platform = .windows });
    try expectEqual(check.Outcome.not_set_up, unset.outcome);
    try expect(std.mem.indexOf(u8, unset.summary, "thumbprint") != null);
    const unset_mac = try check.run(arena, io, .{ .source = .{ .file = missing } }, try sandbox.sub("scratch"), .{ .platform = .macos });
    try expectEqual(check.Outcome.not_set_up, unset_mac.outcome);

    // A file that holds a password is refused whole, with the sentence to act on.
    const broken = try sandbox.sub("broken.json");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = broken, .data = "{\"zigame_signing\":1,\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\",\"password\":\"x\"}}" });
    const refused = try check.run(arena, io, .{ .source = .{ .file = broken } }, try sandbox.sub("scratch"), .{ .platform = .windows });
    try expectEqual(check.Outcome.failed, refused.outcome);
    try expect(std.mem.indexOf(u8, refused.detail, "passwords never go in this file") != null);

    const linux = try check.run(arena, io, .{ .source = .{ .file = missing } }, try sandbox.sub("scratch"), .{ .platform = .other });
    try expectEqual(check.Outcome.not_here, linux.outcome);
    try expect(std.mem.indexOf(u8, linux.summary, "not code-signed") != null);
}

test "on macOS the Test signs a scratch app, verifies it with codesign and asks whether the notary profile answers, never notarising" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const codesign = try fakes.path(allocator, "codesign");
    defer allocator.free(codesign);
    const xcrun = try fakes.path(allocator, "xcrun");
    defer allocator.free(xcrun);
    const keychain = try sandbox.sub("ci.keychain-db");
    var patch: std.Io.Writer.Allocating = .init(allocator);
    defer patch.deinit();
    try std.json.Stringify.value(.{ .macos = .{
        .identity = identity,
        .notary_profile = "zigame-notary",
        .notary_keychain = keychain,
        .codesign = codesign,
        .xcrun = xcrun,
    } }, .{}, &patch.writer);
    const config = try sandbox.sub("signing.json");
    try signing.saveAt(allocator, io, config, patch.written(), null);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try check.run(arena_state.allocator(), io, .{ .source = .{ .file = config } }, try sandbox.sub("scratch"), .{ .platform = .macos });
    try expectEqual(check.Outcome.passed, result.outcome);
    try expect(std.mem.indexOf(u8, result.summary, "\"zigame-notary\" answers") != null);

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 3), calls.len);
    try expectEqualStrings("codesign", calls[0][0]);
    try expect(contains(calls[0], "--sign"));
    try expect(contains(calls[0], identity));
    try expect(std.mem.endsWith(u8, calls[0][calls[0].len - 1], check.scratch_name ++ ".app"));
    try expectEqualStrings("codesign", calls[1][0]);
    try expectEqualStrings("--verify", calls[1][1]);
    try expect(contains(calls[1], "--strict"));
    // The profile is asked, in its own keychain; nothing is submitted.
    try expectEqualStrings("xcrun", calls[2][0]);
    try expectEqualStrings("notarytool", calls[2][1]);
    try expectEqualStrings("history", calls[2][2]);
    try expect(contains(calls[2], "zigame-notary"));
    try expect(contains(calls[2], keychain));
    for (calls) |call| try expect(!contains(call, "submit"));
}

test "the summary quotes the tool's error in one line, however signtool wraps it" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What the real signtool printed for a self-signed certificate on
    // 2026-09-27: a header, a count that says "errors", then the message
    // wrapped onto an indented second line.
    const real =
        "File: C:\\scratch\\zigame-signing-test.exe\r\nIndex  Algorithm  Timestamp    \r\n========================================\r\n\r\n" ++
        "Number of errors: 1\r\nSignTool Error: A certificate chain processed, but terminated in a root\r\n\tcertificate which is not trusted by the trust provider.\r\n";
    try expectEqualStrings("SignTool Error: A certificate chain processed, but terminated in a root certificate which is not trusted by the trust provider.", try check.gist(arena, real));
    try expectEqualStrings("app.app: valid on disk", try check.gist(arena, "\n  app.app: valid on disk\napp.app: satisfies its Designated Requirement\n"));
    try expectEqualStrings("", try check.gist(arena, " \r\n"));
}

test "the Test's JSON is what the op answers: platform, outcome, summary, detail" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const json = try check.runJson(allocator, io, .{ .source = .{ .file = try sandbox.sub("absent.json") } }, try sandbox.sub("scratch"), .{ .platform = .windows });
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try expectEqualStrings("windows", parsed.value.object.get("platform").?.string);
    try expectEqualStrings("not_set_up", parsed.value.object.get("outcome").?.string);
    try expect(parsed.value.object.get("summary").?.string.len > 0);
    try expect(parsed.value.object.get("detail") != null);
}

// ─── The real signtool (opt-in) ──────────────────────────────────────────────
//
// ⚠ `signtool sign /f <pfx>` imports the file's private key into the user's
// CNG key store (`%APPDATA%\Microsoft\Crypto\Keys`) and LEAVES it there — one
// ~1.8 KB key file per signature, found by this stream on 2026-09-27 (the
// same is true of every `.pfx` build a person signs; docs/PACKAGING.md says
// so). A test that ran on every `zig build test` would litter the person's
// profile, so this one runs only with `ZIGAME_SIGNTOOL_TEST=1`. The
// certificate itself is made in memory by .NET (`CertificateRequest`) and
// written to a `.pfx` in the sandbox: no certificate store is opened.

test "with ZIGAME_SIGNTOOL_TEST=1: a self-signed certificate made in the sandbox signs through the real signtool, and Windows does not trust it" {
    if (!is_windows) return error.SkipZigTest;
    var environ = try signing.readEnviron(allocator);
    defer environ.deinit();
    const wanted = environ.get("ZIGAME_SIGNTOOL_TEST") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, wanted, "1")) return error.SkipZigTest;
    const found = (try signing.findTool(allocator, io, "", "signtool", &environ)) orelse return error.SkipZigTest;
    allocator.free(found);

    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const pfx = try sandbox.sub("self-signed.pfx");
    const script = try sandbox.sub("make-certificate.ps1");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = self_signed_script });
    var password_bytes: [12]u8 = undefined;
    io.random(&password_bytes);
    var password_buffer: [24]u8 = undefined;
    const password = std.fmt.bufPrint(&password_buffer, "{x}", .{&password_bytes}) catch unreachable;
    const made = try std.process.run(allocator, io, .{ .argv = &.{ "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-Out", pfx, "-Password", password } });
    defer allocator.free(made.stdout);
    defer allocator.free(made.stderr);
    if (!made.term.success()) {
        std.debug.print("the certificate script failed: {s}\n", .{made.stderr});
        return error.SkipZigTest;
    }

    // No timestamp server: the test needs no network, and the report says
    // an untimestamped signature dies with its certificate.
    const config = try sandbox.save("{\"windows\":{\"pfx\":\"@PFX@\",\"pfx_password_env\":\"ZIGAME_TEST_PFX_PASSWORD\",\"timestamp_url\":\"@TOOL@\"}}", pfx, "");
    try environ.put("ZIGAME_TEST_PFX_PASSWORD", password);
    const scratch = try sandbox.sub("scratch");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const result = try check.run(arena_state.allocator(), io, .{ .source = .{ .file = config }, .environ = &environ }, scratch, .{ .platform = .windows, .keep_scratch = true });
    std.debug.print("real signtool: {s}: {s}\n{s}\n", .{ @tagName(result.outcome), result.summary, result.detail });
    // Signed — then refused by the Authenticode policy, because nothing on
    // this computer trusts a certificate made a second ago.
    try expectEqual(check.Outcome.untrusted, result.outcome);
    try expect(std.mem.indexOf(u8, result.detail, "not trusted") != null);
    try expect(std.mem.indexOf(u8, result.detail, password) == null);
    // …and the scratch program really carries a certificate table now.
    const program = try std.fs.path.join(allocator, &.{ scratch, check.scratch_name ++ ".exe" });
    defer allocator.free(program);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, program, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    try expect(bytes.len > check.scratch_program.len);
    try expect(std.mem.readInt(u32, bytes[support.security_entry_offset..][0..4], .little) != 0);
}

/// A code-signing certificate made in memory by .NET and exported to a `.pfx`
/// (`-Out`, `-Password`); valid for two days, trusted by nothing.
const self_signed_script =
    \\param([string]$Out, [string]$Password)
    \\$ErrorActionPreference = 'Stop'
    \\$rsa = New-Object System.Security.Cryptography.RSACng 2048
    \\$name = New-Object System.Security.Cryptography.X509Certificates.X500DistinguishedName 'CN=zigame signing test'
    \\$request = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest($name, $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    \\$usages = New-Object System.Security.Cryptography.OidCollection
    \\$null = $usages.Add((New-Object System.Security.Cryptography.Oid '1.3.6.1.5.5.7.3.3'))
    \\$request.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($usages, $false)))
    \\$request.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension([System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature, $false)))
    \\$now = [DateTimeOffset]::UtcNow
    \\$certificate = $request.CreateSelfSigned($now.AddDays(-1), $now.AddDays(2))
    \\[IO.File]::WriteAllBytes($Out, $certificate.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $Password))
    \\
;

// ─── Helpers ─────────────────────────────────────────────────────────────────

fn contains(call: []const []const u8, word: []const u8) bool {
    for (call) |arg| {
        if (std.mem.eql(u8, arg, word)) return true;
    }
    return false;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A temp folder; every path it hands out lives until `deinit`.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try arena.allocator().dupe(u8, buffer[0..length]);
        return .{ .tmp = tmp, .arena = arena, .root = root };
    }

    fn deinit(self: *Sandbox) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.root;
    }

    fn sub(self: *Sandbox, relative: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
    }

    /// A setup naming a certificate in the store, signed by the fake `tool`.
    fn windowsStore(self: *Sandbox, fakes: *const support.FakeTools, tool: []const u8) ![]const u8 {
        const tool_path = try fakes.path(self.arena.allocator(), tool);
        return self.save("{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\",\"timestamp_url\":\"http://timestamp.example\",\"signtool\":\"@TOOL@\"}}", "", tool_path);
    }

    /// `template` with `@PFX@` and `@TOOL@` replaced (JSON-escaped), saved
    /// through `signing.saveAt` as `zigame signing set` saves it.
    fn save(self: *Sandbox, template: []const u8, pfx: []const u8, tool: []const u8) ![]const u8 {
        const arena = self.arena.allocator();
        const with_pfx = try std.mem.replaceOwned(u8, arena, template, "@PFX@", try escaped(arena, pfx));
        const patch = try std.mem.replaceOwned(u8, arena, with_pfx, "@TOOL@", try escaped(arena, tool));
        const config = try self.sub("signing.json");
        try signing.saveAt(allocator, io, config, patch, null);
        return config;
    }
};

/// A string as it goes between JSON quotes.
fn escaped(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const quoted = try std.json.Stringify.valueAlloc(arena, text, .{});
    return quoted[1 .. quoted.len - 1];
}
