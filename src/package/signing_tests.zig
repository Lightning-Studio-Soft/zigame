//! Signing hooks (`signing.zig`): where the person's setup
//! lives, what it may and may not hold, the order `zigame build` signs in, and
//! what the report and the status say. Every tool is a fake that records its
//! argv (`signing_test_support.FakeTools`); nothing here touches a real
//! certificate, keychain or network. Core tier: part of `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const bundle = @import("bundle.zig");
const signing = @import("signing.zig");
const single_file = @import("single_file.zig");
const update = @import("update.zig");
const sign_key = @import("manifest_sign.zig");
const project_mod = @import("../project/project.zig");
const support = @import("signing_test_support.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const is_windows = builtin.os.tag == .windows;

const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";
const identity = "Developer ID Application: Jane Doe (TEAM123456)";

// ─── Where it lives, and what it may hold ────────────────────────────────────

test "the signing setup lives in the per-user config directory, never in a project" {
    if (is_windows) {
        const path = signing.configPathWith(allocator, .{ .app_data = "C:\\Users\\x\\AppData\\Roaming" }).?;
        defer allocator.free(path);
        try expectEqualStrings("C:\\Users\\x\\AppData\\Roaming\\zigame\\signing.json", path);
        const from_home = signing.configPathWith(allocator, .{ .home = "C:\\Users\\x" }).?;
        defer allocator.free(from_home);
        try expectEqualStrings("C:\\Users\\x\\AppData\\Roaming\\zigame\\signing.json", from_home);
    } else {
        const path = signing.configPathWith(allocator, .{ .xdg_config_home = "/home/x/.config" }).?;
        defer allocator.free(path);
        try expectEqualStrings("/home/x/.config/zigame/signing.json", path);
        const from_home = signing.configPathWith(allocator, .{ .home = "/home/x" }).?;
        defer allocator.free(from_home);
        try expectEqualStrings("/home/x/.config/zigame/signing.json", from_home);
    }
    try expect(signing.configPathWith(allocator, .{}) == null);
}

test "a password never goes in the file: set refuses one, and a file holding one is not read" {
    try expectError(error.PasswordInFile, signing.applyPatch(allocator, null, "{\"windows\":{\"pfx\":\"C:\\\\certs\\\\studio.pfx\",\"pfx_password\":\"hunter2\"}}", null));
    try expectError(error.PasswordInFile, signing.applyPatch(allocator, null, "{\"windows\":{\"password\":\"hunter2\"}}", null));
    try expectError(error.PasswordInFile, signing.applyPatch(allocator, null, "{\"macos\":{\"identity\":\"x\",\"app_specific_password\":\"abcd-efgh\"}}", null));
    try expectError(error.PasswordInFile, signing.parse(allocator,
        \\{"zigame_signing":1,"windows":{"thumbprint":"0123456789ABCDEF0123456789ABCDEF01234567","Password":"hunter2"}}
    ));
    // Naming the VARIABLE that holds it is the way.
    const absolute_pfx = if (is_windows) "C:\\\\certs\\\\studio.pfx" else "/home/x/certs/studio.pfx";
    const patch = try std.fmt.allocPrint(allocator, "{{\"windows\":{{\"pfx\":\"{s}\",\"pfx_password_env\":\"STUDIO_PFX_PASSWORD\"}}}}", .{absolute_pfx});
    defer allocator.free(patch);
    const text = try signing.applyPatch(allocator, null, patch, null);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"pfx_password_env\": \"STUDIO_PFX_PASSWORD\"") != null);
}

test "set merges into what is there, a null field goes back to its default, a null platform goes" {
    const first = try signing.applyPatch(allocator, null, "{\"windows\":{\"thumbprint\":\"01 23 45 67 89 AB CD EF 01 23 45 67 89 AB CD EF 01 23 45 67\"}}", null);
    defer allocator.free(first);
    var parsed = try signing.parse(allocator, first);
    try expectEqual(@as(u32, signing.format_version), parsed.value.zigame_signing);
    try expectEqualStrings(signing.default_timestamp_url, parsed.value.windows.?.timestamp_url);
    parsed.deinit();

    const second = try signing.applyPatch(allocator, first, "{\"windows\":{\"timestamp_url\":\"http://timestamp.example\"},\"macos\":{\"identity\":\"" ++ identity ++ "\",\"notary_profile\":\"zigame-notary\"}}", null);
    defer allocator.free(second);
    parsed = try signing.parse(allocator, second);
    try expectEqualStrings("http://timestamp.example", parsed.value.windows.?.timestamp_url);
    try expect(parsed.value.windows.?.thumbprint.len > 0); // kept
    try expectEqualStrings(identity, parsed.value.macos.?.identity);
    parsed.deinit();

    const third = try signing.applyPatch(allocator, second, "{\"windows\":{\"timestamp_url\":null},\"macos\":null}", null);
    defer allocator.free(third);
    parsed = try signing.parse(allocator, third);
    defer parsed.deinit();
    try expectEqualStrings(signing.default_timestamp_url, parsed.value.windows.?.timestamp_url);
    try expect(parsed.value.macos == null);
}

test "set keeps what another zigame sets at that moment" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "signing.json" });
    defer allocator.free(file);
    const Set = struct {
        file: []const u8,

        pub fn run(self: @This(), own: std.Io) !void {
            try signing.saveAt(std.heap.page_allocator, own, self.file, "{\"macos\":{\"identity\":\"" ++ identity ++ "\"}}", null);
        }
    };
    const theirs = try signing.applyPatch(allocator, null, "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}", null);
    defer allocator.free(theirs);
    try whole_file_testing.whileAnotherWrites(io, file, theirs, Set{ .file = file });
    var both = (try signing.load(allocator, io, file)).?;
    defer both.deinit();
    try expect(std.ascii.eqlIgnoreCase(thumbprint, both.value.windows.?.thumbprint));
    try expectEqualStrings(identity, both.value.macos.?.identity);
}

test "a setup that breaks a rule is refused and names the field" {
    const Case = struct { patch: []const u8, field: []const u8 };
    const pfx = if (is_windows) "C:\\\\certs\\\\studio.pfx" else "/certs/studio.pfx";
    const cases = [_]Case{
        .{ .patch = "{\"windows\":{}}", .field = "windows" },
        .{ .patch = "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\",\"pfx\":\"" ++ pfx ++ "\",\"pfx_password_env\":\"X\"}}", .field = "windows" },
        .{ .patch = "{\"windows\":{\"thumbprint\":\"not hex at all\"}}", .field = "windows.thumbprint" },
        .{ .patch = "{\"windows\":{\"pfx\":\"certs/studio.pfx\",\"pfx_password_env\":\"X\"}}", .field = "windows.pfx" },
        .{ .patch = "{\"windows\":{\"pfx\":\"" ++ pfx ++ "\"}}", .field = "windows.pfx_password_env" },
        .{ .patch = "{\"windows\":{\"pfx\":\"" ++ pfx ++ "\",\"pfx_password_env\":\"1BAD NAME\"}}", .field = "windows.pfx_password_env" },
        .{ .patch = "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\",\"timestamp_url\":\"ftp://x\"}}", .field = "windows.timestamp_url" },
        .{ .patch = "{\"macos\":{\"notary_profile\":\"zigame-notary\"}}", .field = "macos.identity" },
    };
    for (cases) |case| {
        var problem: signing.Problem = undefined;
        try expectError(error.InvalidSigning, signing.applyPatch(allocator, null, case.patch, &problem));
        try expectEqualStrings(case.field, problem.field);
        try expect(problem.message.len > 20);
    }
    // Not our shape at all.
    try expectError(error.NotASigningFile, signing.applyPatch(allocator, null, "{\"linux\":{}}", null));
    try expectError(error.NotASigningFile, signing.parse(allocator, "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}"));
}

// ─── Signing what a build made ───────────────────────────────────────────────

test "zigame build signs the single file after its payload is appended, and publishes the signed bytes" {
    // D15, proved rather than asserted: signtool is handed the single file
    // WITH its payload and trailer already there (the snapshot the fake takes
    // when it is called), the single file's launcher is the folder's launcher
    // as it was BEFORE that one was signed, the signed file still plays, and
    // the updater's manifest names the signed bytes.
    if (!is_windows) return error.SkipZigTest; // signtool, and the fake that signs like it, are Windows's
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const config = try sandbox.writeConfig(.{ .windows_store = signtool });
    defer allocator.free(config);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sign_key.writeSecret(allocator, io, project_dir, sign_key.generate(io));

    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try sandbox.build(project_dir, .{ .source = .{ .file = config } }, true, "https://example.test/mygame", &report);
    defer result.deinit();

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 2), calls.len);
    const folder_exe = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(folder_exe);
    const single = result.single_file.?.path;
    try expectEqualStrings(folder_exe, calls[0][calls[0].len - 1]);
    try expectEqualStrings(single, calls[1][calls[1].len - 1]);
    for (calls) |call| {
        try expectArgv(call, &.{ "signtool", "sign", "/fd", "SHA256", "/sha1", thumbprint, "/tr", "http://timestamp.example", "/td", "SHA256", "/d", "My Game" });
    }

    // At signing time the single file already carried its payload, digest
    // and trailer, and no signature: appended first, signed second.
    const at_signing = try fakes.snapshot(allocator, 2);
    defer allocator.free(at_signing);
    var then = try openReader(at_signing);
    defer then.close();
    const unsigned_trailer = (try single_file.locate(&then.reader)).payload;
    try expect(unsigned_trailer.digest != null);
    try expect((try single_file.readImage(&then.reader, try then.reader.getSize())).certificates == null);

    // It was packed from the folder's launcher as it was BEFORE that was
    // signed: byte for byte the snapshot signtool got of the folder exe.
    const folder_then = try fakes.snapshot(allocator, 1);
    defer allocator.free(folder_then);
    const launcher_before = try readAll(folder_then);
    defer allocator.free(launcher_before);
    const single_then = try readAll(at_signing);
    defer allocator.free(single_then);
    try expectEqual(@as(u64, launcher_before.len), unsigned_trailer.offset);
    try std.testing.expectEqualSlices(u8, launcher_before, single_then[0..launcher_before.len]);
    const single_bytes = try readAll(single);
    defer allocator.free(single_bytes);

    // Signed, the file is longer, still plays, and is what the updater names.
    try expect(single_bytes.len > (try std.Io.Dir.cwd().statFile(io, at_signing, .{})).size);
    try expectEqual(@as(u64, single_bytes.len), result.single_file.?.total_bytes);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    var prepared = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer prepared.deinit();
    try expect(prepared.extracted);
    const published = result.update.?;
    const published_digest = try update.hashFile(allocator, io, published.artefact_path);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(single_bytes, &digest, .{});
    var digest_hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&digest_hex, "{x}", .{digest});
    try expectEqualStrings(&digest_hex, &published_digest);

    // And the report says so, a line per executable.
    try expectEqual(@as(usize, 2), result.signing.entries.items.len);
    for (result.signing.entries.items) |entry| {
        try expectEqual(signing.Outcome.signed, entry.outcome);
        try expect(std.mem.indexOf(u8, entry.note, "01234567... in your store") != null);
    }
}

test "an unconfigured machine still builds, and the report says what players will see" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const nowhere = try sandbox.sub("no-such-config/signing.json");
    defer allocator.free(nowhere);

    var result = try sandbox.build(project_dir, .{ .source = .{ .file = nowhere } }, true, null, null);
    defer result.deinit();
    try expectEqual(@as(usize, 2), result.signing.entries.items.len);
    for (result.signing.entries.items) |entry| {
        try expectEqual(signing.Outcome.unsigned, entry.outcome);
        try expect(std.mem.indexOf(u8, entry.note, "SmartScreen") != null);
        try expect(std.mem.indexOf(u8, entry.note, "zigame signing set") != null);
    }
    // `.none`, the library default, neither signs nor says anything.
    var quiet = try sandbox.buildInto(project_dir, .{}, true, null, null, "quiet");
    defer quiet.deinit();
    try expectEqual(@as(usize, 0), quiet.signing.entries.items.len);
}

test "a signing failure fails the build with signtool's own words, and nothing is published" {
    if (!is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const failing = try fakes.path(allocator, "failing");
    defer allocator.free(failing);
    const config = try sandbox.writeConfig(.{ .windows_store = failing });
    defer allocator.free(config);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    try sign_key.writeSecret(allocator, io, project_dir, sign_key.generate(io));

    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(error.SigningFailed, sandbox.build(project_dir, .{ .source = .{ .file = config } }, true, "https://example.test/mygame", &report));
    const message = report.signing_failure.?;
    try expect(std.mem.indexOf(u8, message, "No certificates were found that met all the given criteria.") != null);
    try expect(std.mem.indexOf(u8, message, "(exit 1)") != null);
    try expect(std.mem.indexOf(u8, message, "command: failing.cmd sign /fd SHA256 /sha1 " ++ thumbprint) != null);
    // An unsigned build is never published as an update.
    const update_dir = try sandbox.sub("dist/My Game-update");
    defer allocator.free(update_dir);
    try expect(!exists(update_dir));
    // The game it was to sign stays, whole: it runs without a signature too.
    for ([_][]const u8{ "dist/My Game/zigame-launch.json", "dist/My Game/My Game.exe" }) |file| {
        const built = try sandbox.sub(file);
        defer allocator.free(built);
        try expect(exists(built));
    }
}

test "a .pfx password comes from the variable the setup names and never reaches a report" {
    if (!is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const pfx = try sandbox.sub("certs/studio.pfx");
    defer allocator.free(pfx);
    try writePath(pfx, "not really a certificate");
    const config = try sandbox.writeConfig(.{ .windows_pfx = .{ .tool = signtool, .pfx = pfx } });
    defer allocator.free(config);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("ZIGAME_TEST_PFX_PASSWORD", "hunter2");
    var result = try sandbox.build(project_dir, .{ .source = .{ .file = config }, .environ = &environ }, false, null, null);
    defer result.deinit();
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 1), calls.len);
    try expectArgv(calls[0], &.{ "signtool", "sign", "/fd", "SHA256", "/f", pfx, "/p", "hunter2", "/tr", signing.default_timestamp_url, "/td", "SHA256", "/d", "My Game" });
    for (result.signing.entries.items) |entry| try expect(std.mem.indexOf(u8, entry.note, "hunter2") == null);

    // Unset, the build stops and names the variable — not the password.
    var empty = std.process.Environ.Map.init(allocator);
    defer empty.deinit();
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(error.SigningFailed, sandbox.buildInto(project_dir, .{ .source = .{ .file = config }, .environ = &empty }, false, null, &report, "again"));
    try expect(std.mem.indexOf(u8, report.signing_failure.?, "ZIGAME_TEST_PFX_PASSWORD") != null);

    // A tool that fails quotes its command with the password blanked out.
    const failing = try fakes.path(allocator, "failing");
    defer allocator.free(failing);
    const failing_config = try sandbox.writeConfigAt("failing.json", .{ .windows_pfx = .{ .tool = failing, .pfx = pfx } });
    defer allocator.free(failing_config);
    var failed = bundle.Report{};
    defer failed.deinit(allocator);
    try expectError(error.SigningFailed, sandbox.buildInto(project_dir, .{ .source = .{ .file = failing_config }, .environ = &environ }, false, null, &failed, "failed"));
    try expect(std.mem.indexOf(u8, failed.signing_failure.?, "/p ********") != null);
    try expect(std.mem.indexOf(u8, failed.signing_failure.?, "hunter2") == null);
}

test "a .pfx inside the project is refused, because the build would ship it" {
    if (!is_windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const pfx = try std.fs.path.join(allocator, &.{ project_dir, "certs", "studio.pfx" });
    defer allocator.free(pfx);
    try writePath(pfx, "a certificate someone put in the wrong place");
    const config = try sandbox.writeConfig(.{ .windows_pfx = .{ .tool = signtool, .pfx = pfx } });
    defer allocator.free(config);

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("ZIGAME_TEST_PFX_PASSWORD", "hunter2");
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(error.SigningFailed, sandbox.build(project_dir, .{ .source = .{ .file = config }, .environ = &environ }, false, null, &report));
    try expect(std.mem.indexOf(u8, report.signing_failure.?, "inside the project") != null);
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 0), calls.len);
}

test "a broken signing file fails the build and says why" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const config = try sandbox.sub("signing.json");
    defer allocator.free(config);
    try writePath(config, "{\"zigame_signing\":1,\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\",\"password\":\"hunter2\"}}");
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(error.SigningFailed, sandbox.build(project_dir, .{ .source = .{ .file = config } }, false, null, &report));
    try expect(std.mem.indexOf(u8, report.signing_failure.?, "passwords never go in this file") != null);
}

// ─── macOS ───────────────────────────────────────────────────────────────────

test "a Developer ID signs the .app, then it is notarised and stapled" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const config = try sandbox.writeMacConfig(&fakes, "zigame-notary");
    defer allocator.free(config);
    const app = try sandbox.fakeApp();
    defer allocator.free(app);

    var signer = try signing.Signer.init(allocator, io, .{ .source = .{ .file = config } }, null);
    defer signer.deinit();
    try signer.signMacApp(app);

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 4), calls.len);
    try expectArgv(calls[0], &.{ "codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, app });
    const zip = try std.fmt.allocPrint(allocator, "{s}-notarize.zip", .{app});
    defer allocator.free(zip);
    try expectArgv(calls[1], &.{ "ditto", "-c", "-k", "--keepParent", app, zip });
    try expectArgv(calls[2], &.{ "xcrun", "notarytool", "submit", zip, "--keychain-profile", "zigame-notary", "--wait" });
    try expectArgv(calls[3], &.{ "xcrun", "stapler", "staple", app });
    // The zip was only the upload.
    try expect(!exists(zip));
    const entry = signer.report.entries.items[0];
    try expectEqual(signing.Outcome.notarized, entry.outcome);
    try expect(std.mem.indexOf(u8, entry.note, "notarised and stapled") != null);
}

test "a game's libraries are signed before it, but one of a team's, and it may load them" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const config = try sandbox.writeMacConfig(&fakes, "");
    defer allocator.free(config);
    const app = try sandbox.fakeApp();
    defer allocator.free(app);
    const permission = try std.fmt.allocPrint(allocator, "{s}-entitlements.plist", .{app});
    defer allocator.free(permission);
    var signer = try signing.Signer.init(allocator, io, .{ .source = .{ .file = config } }, null);
    defer signer.deinit();

    // The fake `codesign -dv` answers with what is in the file. A name that only looks
    // like a library's is none.
    const Carried = struct { rel: []const u8, text: []const u8, signed: usize };
    for ([_]Carried{
        .{ .rel = "about.dylib.md", .text = "words", .signed = 0 },
        .{ .rel = ".native" ++ std.fs.path.sep_str ++ "zigame-native.dylib", .text = "Signature=adhoc\nTeamIdentifier=not set\n", .signed = 1 },
        .{ .rel = "runtime" ++ std.fs.path.sep_str ++ "libother.DYLIB", .text = "TeamIdentifier=ABCDE12345\n", .signed = 0 },
    }) |carried| {
        const path = try std.fs.path.join(allocator, &.{ app, "Contents", "Resources", "game", carried.rel });
        defer allocator.free(path);
        try writePath(path, carried.text);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fakes.log, .data = "" });
        try signer.signMacApp(app);
        const calls = try fakes.calls(allocator, io);
        defer support.freeCalls(allocator, calls);
        const app_call = calls[calls.len - 1];
        if (std.mem.endsWith(u8, carried.rel, ".md")) {
            try expectEqual(@as(usize, 1), calls.len);
            try expectArgv(app_call, &.{ "codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, app });
        } else {
            try expectEqual(2 + carried.signed, calls.len);
            try expectArgv(calls[0], &.{ "codesign", "-dv", "--verbose=2", path });
            if (carried.signed == 1) try expectArgv(calls[1], &.{ "codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, path });
            try expectArgv(app_call, &.{ "codesign", "--force", "--options", "runtime", "--timestamp", "--entitlements", permission, "--sign", identity, app });
        }
        try std.Io.Dir.cwd().deleteFile(io, path);
    }
    // The file was only for the tool.
    try expect(!exists(permission));
}

test "signed without a notary profile, the report says Gatekeeper still blocks a download" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const config = try sandbox.writeMacConfig(&fakes, "");
    defer allocator.free(config);
    const app = try sandbox.fakeApp();
    defer allocator.free(app);

    var signer = try signing.Signer.init(allocator, io, .{ .source = .{ .file = config } }, null);
    defer signer.deinit();
    try signer.signMacApp(app);
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 1), calls.len);
    const entry = signer.report.entries.items[0];
    try expectEqual(signing.Outcome.signed, entry.outcome);
    try expect(std.mem.indexOf(u8, entry.note, "Gatekeeper still blocks it") != null);

    // And with no macOS block at all, one line and no tool.
    const windows_only = try sandbox.writeConfigAt("windows-only.json", .{ .windows_store = "" });
    defer allocator.free(windows_only);
    var quiet = try signing.Signer.init(allocator, io, .{ .source = .{ .file = windows_only } }, null);
    defer quiet.deinit();
    try quiet.signMacApp(app);
    try expectEqual(signing.Outcome.unsigned, quiet.report.entries.items[0].outcome);
    try expect(std.mem.indexOf(u8, quiet.report.entries.items[0].note, "Gatekeeper") != null);
}

// ─── What the person — and the agent — may read ──────────────────────────────

test "with no Developer ID, the .app gets a signature of its own, so the Mac that made it can start it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest; // codesign is a Mac's
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const app = try sandbox.fakeApp();
    defer allocator.free(app);
    const nowhere = try sandbox.sub("no-such-config/signing.json");
    defer allocator.free(nowhere);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", fakes.dir); // the fake codesign, never the real one

    var signer = try signing.Signer.init(allocator, io, .{ .source = .{ .file = nowhere }, .environ = &environ }, null);
    defer signer.deinit();
    try signer.signMacApp(app);

    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 1), calls.len);
    try expectArgv(calls[0], &.{ "codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", app });
    // Still nothing a player can download: the report must not read as signed.
    const entry = signer.report.entries.items[0];
    try expectEqual(signing.Outcome.unsigned, entry.outcome);
    try expect(std.mem.indexOf(u8, entry.note, "this Mac only") != null);
    try expect(std.mem.indexOf(u8, entry.note, "Gatekeeper blocks") != null);
}

test "a Mac game's launcher copied out of zigame.app is signed again, before the payload goes in" {
    if (builtin.os.tag != .macos) return error.SkipZigTest; // codesign is a Mac's
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const project_dir = try sandbox.project();
    defer allocator.free(project_dir);
    const nowhere = try sandbox.sub("no-such-config/signing.json");
    defer allocator.free(nowhere);
    const out_dir = try sandbox.sub("dist");
    defer allocator.free(out_dir);
    const executable = try sandbox.sub("zigame");
    defer allocator.free(executable);
    const program = "\xcf\xfa\xed\xfe a Mach-O stands here";
    try writePath(executable, program);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", fakes.dir); // the fake codesign, never the real one

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = out_dir,
        .executable = executable,
        .single_file = true,
        .signing = .{ .source = .{ .file = nowhere }, .environ = &environ },
    }, null);
    defer result.deinit();

    const launcher = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(launcher);
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 2), calls.len);
    // The fake knows no signature on a bare file, as codesign finds none that holds.
    try expectArgv(calls[0], &.{ "codesign", "--verify", "--strict", launcher });
    try expectArgv(calls[1], &.{ "codesign", "--force", "--sign", "-", "--timestamp=none", launcher });
    // The fake's signature is the word it appends: both games start from the signed launcher.
    for ([_][]const u8{ launcher, result.single_file.?.path }) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 20));
        defer allocator.free(bytes);
        try expect(std.mem.startsWith(u8, bytes, program ++ "sealed"));
    }
}

test "the status says whether signing is ready, and never holds a secret" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var fakes = try support.FakeTools.init(allocator, io, sandbox.path());
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    const pfx = try sandbox.sub("certs/studio.pfx");
    defer allocator.free(pfx);
    try writePath(pfx, "x");
    const config = try sandbox.writeConfig(.{ .windows_pfx = .{ .tool = signtool, .pfx = pfx } });
    defer allocator.free(config);

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("ZIGAME_TEST_PFX_PASSWORD", "hunter2");
    const json = try signing.statusJson(allocator, io, .{ .source = .{ .file = config }, .environ = &environ });
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "hunter2") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectEqualStrings("ok", root.get("file").?.string);
    const windows = root.get("windows").?.object;
    try expect(windows.get("configured").?.bool);
    try expectEqualStrings("pfx file", windows.get("method").?.string);
    try expectEqualStrings("ZIGAME_TEST_PFX_PASSWORD", windows.get("password_env").?.string);
    try expect(windows.get("password_set").?.bool);
    try expect(windows.get("ready").?.bool);
    try expect(!root.get("macos").?.object.get("configured").?.bool);
    try expectEqual(@as(usize, 3), root.get("explained").?.array.items.len);

    // Unset variable: configured, not ready, and it says why.
    var empty = std.process.Environ.Map.init(allocator);
    defer empty.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const unset = try signing.readStatus(arena.allocator(), io, .{ .source = .{ .file = config }, .environ = &empty });
    try expect(unset.windows.configured and !unset.windows.ready and !unset.windows.password_set);
    try expect(std.mem.indexOf(u8, unset.windows.problem, "not set") != null);
    // No file: "missing", nothing configured.
    const nowhere = try sandbox.sub("nowhere.json");
    defer allocator.free(nowhere);
    const missing = try signing.readStatus(arena.allocator(), io, .{ .source = .{ .file = nowhere }, .environ = &empty });
    try expectEqualStrings("missing", missing.file);
    try expect(!missing.windows.configured and !missing.macos.configured);
}

test "the text the publish sheet shows names what players click, and no price" {
    try expect(std.mem.indexOf(u8, signing.reality.windows.body, "Windows protected your PC") != null);
    try expect(std.mem.indexOf(u8, signing.reality.windows.body, "More info") != null);
    try expect(std.mem.indexOf(u8, signing.reality.windows.body, "Run anyway") != null);
    try expect(std.mem.indexOf(u8, signing.reality.macos.body, "Open Anyway") != null);
    try expect(std.mem.indexOf(u8, signing.reality.macos.body, "Control-click") != null);
    try expect(std.mem.indexOf(u8, signing.reality.macos.body, "xattr -d com.apple.quarantine") != null);
    for (signing.reality.all) |paragraph| {
        for ([_][]const u8{ "$", "\u{20AC}", "\u{00A3}", "USD", "EUR" }) |currency| {
            try expect(std.mem.indexOf(u8, paragraph.body, currency) == null);
        }
    }
}

test "the text on Windows says what a new version starts from, and what Smart App Control refuses" {
    // Somebody pays for a certificate on these words.
    for ([_][]const u8{
        "every new version starts again from nothing",
        "no kind of certificate skips that wait",
        "Where Smart App Control is on",
        "refused outright, with no Run anyway",
        "one with a valid signature runs",
    }) |words| {
        if (std.mem.indexOf(u8, signing.reality.windows.body, words) == null) {
            std.debug.print("the text does not say \"{s}\"\n", .{words});
            return error.NotSaid;
        }
    }
}

test "signtool is found where the person put it, on PATH, or in the newest Windows SDK" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const exe = if (is_windows) "signtool.exe" else "signtool";
    const on_path = try sandbox.sub("bin");
    defer allocator.free(on_path);
    const path_tool = try std.fs.path.join(allocator, &.{ on_path, exe });
    defer allocator.free(path_tool);
    try writePath(path_tool, "MZ");
    const path_value = try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ "no-such-dir", @as(u8, if (is_windows) ';' else ':'), on_path });
    defer allocator.free(path_value);
    const found = (try signing.findOnPath(allocator, io, exe, path_value)).?;
    defer allocator.free(found);
    try expectEqualStrings(path_tool, found);

    // Three SDKs; the newest one that actually has the tool wins.
    const program_files = try sandbox.sub("Program Files (x86)");
    defer allocator.free(program_files);
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86 => "x86",
        else => "x64",
    };
    for ([_][]const u8{ "10.0.19041.0", "10.0.26100.0" }) |version| {
        const tool = try std.fs.path.join(allocator, &.{ program_files, "Windows Kits", "10", "bin", version, arch, "signtool.exe" });
        defer allocator.free(tool);
        try writePath(tool, "MZ");
    }
    const empty_sdk = try std.fs.path.join(allocator, &.{ program_files, "Windows Kits", "10", "bin", "10.0.99999.0", arch });
    defer allocator.free(empty_sdk);
    try std.Io.Dir.cwd().createDirPath(io, empty_sdk);
    const newest = (try signing.findInWindowsKits(allocator, io, program_files)).?;
    defer allocator.free(newest);
    try expect(std.mem.indexOf(u8, newest, "10.0.26100.0") != null);
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// `call` begins with `expected` and ends with the file it signed.
fn expectArgv(call: []const []const u8, expected: []const []const u8) !void {
    if (call.len < expected.len) {
        std.debug.print("recorded {d} fields, expected at least {d}\n", .{ call.len, expected.len });
        return error.TestUnexpectedResult;
    }
    for (expected, call[0..expected.len]) |want, got| try expectEqualStrings(want, got);
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn writePath(path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}

fn readAll(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 26));
}

const OpenedFile = struct {
    file: std.Io.File,
    buffer: []u8,
    reader: std.Io.File.Reader,

    fn close(self: *OpenedFile) void {
        self.file.close(io);
        allocator.free(self.buffer);
    }
};

fn openReader(path: []const u8) !OpenedFile {
    const buffer = try allocator.alloc(u8, 64 * 1024);
    errdefer allocator.free(buffer);
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    return .{ .file = file, .buffer = buffer, .reader = file.reader(io, buffer) };
}

/// What `Sandbox.writeConfig` writes.
const ConfigKind = union(enum) {
    /// A store thumbprint; the tool path ("" finds it).
    windows_store: []const u8,
    windows_pfx: struct { tool: []const u8, pfx: []const u8 },
};

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }

    /// A sandbox3d project called "My Game" (caller frees).
    fn project(self: *const Sandbox) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        return dir;
    }

    /// `zigame build` of `project_dir` into `<sandbox>/dist` over a PE launcher.
    fn build(self: *const Sandbox, project_dir: []const u8, setup: signing.Setup, single: bool, update_url: ?[]const u8, report: ?*bundle.Report) !bundle.Result {
        return self.buildInto(project_dir, setup, single, update_url, report, "dist");
    }

    fn buildInto(self: *const Sandbox, project_dir: []const u8, setup: signing.Setup, single: bool, update_url: ?[]const u8, report: ?*bundle.Report, out: []const u8) !bundle.Result {
        const executable = try self.sub("zigame.exe");
        defer allocator.free(executable);
        try support.writeMinimalPe(allocator, io, executable);
        const out_dir = try self.sub(out);
        defer allocator.free(out_dir);
        return bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .executable = executable,
            .customize_windows_executable = false,
            .single_file = single,
            .update_url = update_url,
            .signing = setup,
        }, report);
    }

    fn writeConfig(self: *const Sandbox, kind: ConfigKind) ![]u8 {
        return self.writeConfigAt("signing.json", kind);
    }

    /// A `signing.json` written through `applyPatch`, as `zigame signing set`
    /// writes one. Returns its path (caller frees).
    fn writeConfigAt(self: *const Sandbox, name: []const u8, kind: ConfigKind) ![]u8 {
        const config_path = try self.sub(name);
        errdefer allocator.free(config_path);
        var patch: std.Io.Writer.Allocating = .init(allocator);
        defer patch.deinit();
        var json: std.json.Stringify = .{ .writer = &patch.writer };
        try json.beginObject();
        try json.objectField("windows");
        try json.beginObject();
        switch (kind) {
            .windows_store => |tool| {
                try json.objectField("thumbprint");
                try json.write(thumbprint);
                try json.objectField("timestamp_url");
                try json.write("http://timestamp.example");
                if (tool.len > 0) {
                    try json.objectField("signtool");
                    try json.write(tool);
                }
            },
            .windows_pfx => |pfx| {
                try json.objectField("pfx");
                try json.write(pfx.pfx);
                try json.objectField("pfx_password_env");
                try json.write("ZIGAME_TEST_PFX_PASSWORD");
                try json.objectField("signtool");
                try json.write(pfx.tool);
            },
        }
        try json.endObject();
        try json.endObject();
        try signing.saveAt(allocator, io, config_path, patch.written(), null);
        return config_path;
    }

    fn writeMacConfig(self: *const Sandbox, fakes: *const support.FakeTools, notary_profile: []const u8) ![]u8 {
        const config_path = try self.sub("mac.json");
        errdefer allocator.free(config_path);
        const codesign = try fakes.path(allocator, "codesign");
        defer allocator.free(codesign);
        const xcrun = try fakes.path(allocator, "xcrun");
        defer allocator.free(xcrun);
        const ditto = try fakes.path(allocator, "ditto");
        defer allocator.free(ditto);
        var patch: std.Io.Writer.Allocating = .init(allocator);
        defer patch.deinit();
        var json: std.json.Stringify = .{ .writer = &patch.writer };
        try json.beginObject();
        try json.objectField("macos");
        try json.beginObject();
        try json.objectField("identity");
        try json.write(identity);
        try json.objectField("notary_profile");
        try json.write(notary_profile);
        try json.objectField("codesign");
        try json.write(codesign);
        try json.objectField("xcrun");
        try json.write(xcrun);
        try json.objectField("ditto");
        try json.write(ditto);
        try json.endObject();
        try json.endObject();
        try signing.saveAt(allocator, io, config_path, patch.written(), null);
        return config_path;
    }

    /// `<sandbox>/My Game.app` with an executable in it (caller frees).
    fn fakeApp(self: *const Sandbox) ![]u8 {
        const app = try self.sub("My Game.app");
        errdefer allocator.free(app);
        const executable = try std.fs.path.join(allocator, &.{ app, "Contents", "MacOS", "My Game" });
        defer allocator.free(executable);
        try writePath(executable, "\xcf\xfa\xed\xfe a Mach-O stands here");
        return app;
    }
};
