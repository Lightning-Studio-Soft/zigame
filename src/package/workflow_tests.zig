//! Tests for "Publish from GitHub" (`workflow.zig`): the
//! workflow a project gets, which platforms it builds, and the rules for
//! writing it into the project. Core-only; nothing here talks to GitHub.
const std = @import("std");
const workflow = @import("workflow.zig");
const runtimes = @import("runtimes.zig");
const bundle = @import("bundle.zig");
const rt = @import("runtimes_tests.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const every_platform = [_]rt.Published{
    .{ .target = .windows_x86_64, .bytes = rt.windows_runtime },
    .{ .target = .linux_x86_64, .bytes = rt.linux_runtime },
    .{ .target = .macos_aarch64, .bytes = rt.macos_runtime },
};

test "the workflow builds every pinned platform on its own runner on every v* tag" {
    var network = try rt.Network.init(&every_platform);
    defer network.deinit();
    var planned = try workflow.plan(&network.manifest, &.{});
    const text = try workflow.render(allocator, .{ .name = "My Game", .manifest = &network.manifest, .plan = &planned });
    defer allocator.free(text);

    try expect(std.mem.startsWith(u8, text, workflow.marker));
    try expectContains(text, "\non:\n  push:\n    tags: [\"v*\"]\n");
    try expectContains(text, "\npermissions:\n  contents: write\n");
    try expectContains(text, "  GAME: \"My Game\"\n");
    // One job per platform, each after the release exists, each on its own OS.
    try expectEqual(@as(usize, 3), std.mem.count(u8, text, "    needs: release\n"));
    try expectContains(text, "  windows-x86_64:\n    name: windows-x86_64\n    needs: release\n    runs-on: windows-latest\n");
    try expectContains(text, "  linux-x86_64:\n    name: linux-x86_64\n    needs: release\n");
    try expectContains(text, "    runs-on: ubuntu-22.04\n");
    try expectContains(text, "  macos-aarch64:\n    name: macos-aarch64\n    needs: release\n    runs-on: macos-latest\n");
    // Each runtime by its pinned URL, checked against its pinned digest before it runs.
    for (every_platform) |published| {
        const entry = network.manifest.entry(published.target).?;
        try expectContains(text, entry.url);
        try expectContains(text, entry.sha256);
    }
    // Windows' and Linux's runtimes, and Linux's appimagetool.
    try expectEqual(@as(usize, 3), std.mem.count(u8, text, "| sha256sum -c -"));
    try expectEqual(@as(usize, 1), std.mem.count(u8, text, "| shasum -a 256 -c -"));
    // The version comes from the tag, and each platform builds its own artefacts.
    try expectEqual(@as(usize, 3), std.mem.count(u8, text, "metadata . set \"{\\\"version\\\":\\\"${GITHUB_REF_NAME#v}\\\"}\""));
    try expectContains(text, "build . --out \"$RUNNER_TEMP/dist\" --name \"$GAME\" --single-file --installer\n");
    try expectContains(text, "build . --out \"$RUNNER_TEMP/dist\" --name \"$GAME\" --targz\n");
    try expectContains(text, "build . --out \"$RUNNER_TEMP/dist\" --name \"$GAME\" --mac-app\n");
    // What each platform's tool makes is what gets attached.
    try expectContains(text, "\"$DIST/$GAME-setup.exe\"");
    try expectContains(text, "\"$DIST/my-game-$VERSION-x86_64.AppImage\"");
    try expectContains(text, "\"$DIST/$GAME-$VERSION.dmg\"");
    try expectEqual(@as(usize, 3), std.mem.count(u8, text, "gh release upload \"$GITHUB_REF_NAME\" \"$UP\"/*"));
    try expectContains(text, workflow.appimagetool_url);
    // The download is checked against its pin before it is put on PATH.
    try expectContains(text, "echo \"" ++ workflow.appimagetool_sha256 ++ "  appimagetool\" | sha256sum -c -");
    try expectContains(text, "choco install innosetup");
    try expectWellFormedYaml(text);
}

test "signed, Windows and macOS sign on their own runners from repository secrets the file only names" {
    var network = try rt.Network.init(&every_platform);
    defer network.deinit();
    var planned = try workflow.plan(&network.manifest, &.{});
    const text = try workflow.render(allocator, .{ .name = "My Game", .manifest = &network.manifest, .plan = &planned, .sign = true });
    defer allocator.free(text);
    try expectWellFormedYaml(text);
    const windows = jobOf(text, "  windows-x86_64:\n");
    const linux = jobOf(text, "  linux-x86_64:\n");
    const macos = jobOf(text, "  macos-aarch64:\n");

    // Windows: the .pfx decoded outside the checkout, zigame's own signing
    // pointed at it with the password left in the environment, so the build
    // signs in D15's order — then every executable is checked.
    try expectContains(windows, "          ZIGAME_SIGN_PFX: ${{ secrets.ZIGAME_SIGN_PFX }}\n");
    try expectContains(windows, "SIGN_DIR=\"$(cygpath -m \"$RUNNER_TEMP\")/zigame-sign\"\n");
    try expectContains(windows, "printf '%s' \"$ZIGAME_SIGN_PFX\" | base64 -d > \"$SIGN_DIR/signing.pfx\"\n");
    try expectContains(windows, "signing set \"{\\\"windows\\\":{\\\"pfx\\\":\\\"$SIGN_DIR/signing.pfx\\\",\\\"pfx_password_env\\\":\\\"ZIGAME_SIGN_PASSWORD\\\"}}\"\n");
    try expectContains(windows, "      - name: Build (single file + installer)\n        shell: bash\n        env:\n          ZIGAME_SIGN_PASSWORD: ${{ secrets.ZIGAME_SIGN_PASSWORD }}\n        run: |\n");
    try expectContains(windows, "Add-Content -Path $env:GITHUB_PATH -Value $tool.DirectoryName\n");
    try expectContains(windows, "Get-AuthenticodeSignature -LiteralPath $file");
    try expectContains(windows, "\"$dist\\$env:GAME-single\\$env:GAME.exe\"");
    try expectContains(windows, "\"$dist\\$env:GAME-setup.exe\"");
    try expectInOrder(windows, &.{ "signing set", "- name: Build (single file + installer)", "- name: Check the signatures", "- name: Attach to the release", "- name: Remove the signing certificate" });
    try expectContains(windows, "      - name: Remove the signing certificate\n        if: always()\n");

    // macOS: a keychain of its own, the notary profile stored in it, the
    // identity found in the .p12 — zigame build signs, notarises, staples.
    try expectContains(macos, "security import \"$RUNNER_TEMP/zigame-sign.p12\" -k \"$KEYCHAIN\" -P \"$ZIGAME_MAC_P12_PASSWORD\" -f pkcs12 -T /usr/bin/codesign\n");
    try expectContains(macos, "rm -f \"$RUNNER_TEMP/zigame-sign.p12\"\n");
    try expectContains(macos, "xcrun notarytool store-credentials zigame-notary --apple-id \"$ZIGAME_NOTARY_APPLE_ID\" --team-id \"$ZIGAME_NOTARY_TEAM_ID\" --password \"$ZIGAME_NOTARY_PASSWORD\" --keychain \"$KEYCHAIN\"\n");
    try expectContains(macos, "signing set \"{\\\"macos\\\":{\\\"identity\\\":\\\"$IDENTITY\\\",\\\"notary_profile\\\":\\\"zigame-notary\\\",\\\"notary_keychain\\\":\\\"$KEYCHAIN\\\"}}\"\n");
    try expectContains(macos, "codesign --verify --strict --verbose=2 \"$APP\"\n");
    try expectContains(macos, "xcrun stapler validate \"$APP\"\n");
    try expectContains(macos, "spctl --assess --type execute --verbose \"$APP\"\n");
    try expectInOrder(macos, &.{ "signing set", "- name: Build (.app + .dmg)", "- name: Check the signature", "- name: Attach to the release", "- name: Remove the signing keychain" });

    // Linux is never signed (D27 (3)).
    try expect(std.mem.indexOf(u8, linux, "${{ secrets.") == null);
    try expect(std.mem.indexOf(u8, linux, "signing set") == null);

    // Every secret the jobs read is one the header tells the person to set,
    // each by `gh secret set NAME`, and none has a value in the file.
    const secrets = workflow.secretsFor(planned.targets());
    try expectEqual(@as(usize, 7), secrets.len);
    for (secrets) |name| {
        var needle_buffer: [128]u8 = undefined;
        try expectContains(text, try std.fmt.bufPrint(&needle_buffer, "gh secret set {s}", .{name}));
        try expectContains(text, try std.fmt.bufPrint(&needle_buffer, "${{{{ secrets.{s} }}}}", .{name}));
    }
    var named = std.mem.splitSequence(u8, text, "${{ secrets.");
    _ = named.next();
    while (named.next()) |rest| {
        const name = rest[0 .. std.mem.indexOf(u8, rest, " }}") orelse return error.TestUnexpectedResult];
        var listed = false;
        for (secrets) |secret| listed = listed or std.mem.eql(u8, secret, name);
        if (!listed) {
            std.debug.print("the workflow reads secrets.{s}, which the header does not list\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    try expect(std.mem.indexOf(u8, text, "The builds are unsigned") == null);
}

test "unsigned, the workflow reads no secret and says how to sign; a Linux-only pin needs none" {
    var network = try rt.Network.init(&every_platform);
    defer network.deinit();
    var planned = try workflow.plan(&network.manifest, &.{});
    const text = try workflow.render(allocator, .{ .name = "My Game", .manifest = &network.manifest, .plan = &planned });
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "${{ secrets.") == null);
    try expect(std.mem.indexOf(u8, text, "signing set") == null);
    try expectContains(text, "# The builds are unsigned");
    try expectContains(text, "--sign");
    try expectWellFormedYaml(text);

    var linux_network = try rt.Network.init(&.{.{ .target = .linux_x86_64, .bytes = rt.linux_runtime }});
    defer linux_network.deinit();
    var linux_only = try workflow.plan(&linux_network.manifest, &.{});
    try expectEqual(@as(usize, 0), workflow.secretsFor(linux_only.targets()).len);
    const signed_linux = try workflow.render(allocator, .{ .name = "My Game", .manifest = &linux_network.manifest, .plan = &linux_only, .sign = true });
    defer allocator.free(signed_linux);
    try expect(std.mem.indexOf(u8, signed_linux, "${{ secrets.") == null);
}

test "a platform the engine pins no runtime for gets no job, and the file says why" {
    var network = try rt.Network.init(&.{.{ .target = .linux_x86_64, .bytes = rt.linux_runtime }});
    defer network.deinit();
    var planned = try workflow.plan(&network.manifest, &.{});
    try expectEqual(@as(usize, 1), planned.targets().len);
    try expectEqual(runtimes.Target.linux_x86_64, planned.targets()[0]);
    try expectEqual(@as(usize, 2), planned.skipped().len);
    const text = try workflow.render(allocator, .{ .name = "My Game", .manifest = &network.manifest, .plan = &planned });
    defer allocator.free(text);
    try expectContains(text, "  linux-x86_64:\n");
    try expect(std.mem.indexOf(u8, text, "  windows-x86_64:\n") == null);
    try expect(std.mem.indexOf(u8, text, "  macos-aarch64:\n") == null);
    try expectContains(text, "# Not built: windows-x86_64");
    try expectContains(text, "# Not built: macos-aarch64");
    try expectWellFormedYaml(text);
}

test "asking for a platform with no runtime, or pinning nothing at all, is refused" {
    var network = try rt.Network.init(&.{.{ .target = .linux_x86_64, .bytes = rt.linux_runtime }});
    defer network.deinit();
    try expectError(error.TargetNotPinned, workflow.plan(&network.manifest, &.{.macos_aarch64}));
    var only = try workflow.plan(&network.manifest, &.{.linux_x86_64});
    try expectEqual(@as(usize, 1), only.targets().len);
    try expectEqual(@as(usize, 0), only.skipped().len);

    var empty = try rt.Network.init(&.{});
    defer empty.deinit();
    try expectError(error.NothingPinned, workflow.plan(&empty.manifest, &.{}));
    // The engine as it ships today pins nothing: the workflow says so rather
    // than writing jobs that could only fail.
    var pinned = try runtimes.pinned(allocator);
    defer pinned.deinit();
    if (pinned.pinnedCount() == 0) try expectError(error.NothingPinned, workflow.plan(&pinned, &.{}));
}

test "the file is written into the project, rewritten while zigame's, and a hand-written one is kept unless forced" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    var network = try rt.Network.init(&every_platform);
    defer network.deinit();

    var first = try workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "My Game" });
    defer first.deinit();
    try expect(first.created);
    try expectEqual(@as(usize, 3), first.targets.len);
    const written = try rt.readFile(&.{ project_dir, ".github", "workflows", "zigame-publish.yml" });
    defer allocator.free(written);
    try expect(std.mem.startsWith(u8, written, workflow.marker));

    var again = try workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "My Game" });
    defer again.deinit();
    try expect(!again.created);

    // A person took it over: the first line is theirs now.
    const path = try std.fs.path.join(allocator, &.{ project_dir, ".github", "workflows", "zigame-publish.yml" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "# my own release\nname: mine\n" });
    try expectError(error.NotOurs, workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "My Game" }));
    const kept = try rt.readWhole(path);
    defer allocator.free(kept);
    try expectEqualStrings("# my own release\nname: mine\n", kept);
    var forced = try workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "My Game", .force = true });
    defer forced.deinit();
    const replaced = try rt.readWhole(path);
    defer allocator.free(replaced);
    try expect(std.mem.startsWith(u8, replaced, workflow.marker));

    try expectError(error.EmptyName, workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "***" }));
}

test "a bundle leaves the project's .github behind" {
    var sandbox = try rt.Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    var network = try rt.Network.init(&every_platform);
    defer network.deinit();
    var written = try workflow.write(allocator, io, project_dir, &network.manifest, .{ .name = "My Game" });
    defer written.deinit();
    const launcher = try sandbox.write("zigame.exe", rt.windows_runtime);
    defer allocator.free(launcher);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = launcher,
        .target = .windows_x86_64,
        .host = .windows_x86_64,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();
    try expect(rt.has(&.{ result.root, "game", "project.json" }));
    try expect(!rt.has(&.{ result.root, "game", ".github" }));
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// One job's text: from its `  <key>:` line to the next job's (or the end).
fn jobOf(text: []const u8, start: []const u8) []const u8 {
    const from = std.mem.indexOf(u8, text, start) orelse return "";
    const body = text[from + start.len ..];
    var end = body.len;
    for ([_][]const u8{ "\n  windows-x86_64:\n", "\n  linux-x86_64:\n", "\n  macos-aarch64:\n" }) |next| {
        if (std.mem.indexOf(u8, body, next)) |at| end = @min(end, at);
    }
    return text[from .. from + start.len + end];
}

/// Each needle appears, and after the one before it.
fn expectInOrder(haystack: []const u8, needles: []const []const u8) !void {
    var at: usize = 0;
    for (needles) |needle| {
        const found = std.mem.indexOfPos(u8, haystack, at, needle) orelse {
            std.debug.print("\"{s}\" is missing or out of order in:\n{s}\n", .{ needle, haystack });
            return error.TestExpectedInOrder;
        };
        at = found + needle.len;
    }
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("\"{s}\" is not in the workflow:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// What a YAML reader would trip on first: a tab, an odd indent, a line
/// ending in whitespace, a `run: |` block with nothing under it.
fn expectWellFormedYaml(text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var block_indent: ?usize = null;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.indexOfScalar(u8, line, '\t') != null) return failLine(number, line, "a tab");
        if (line.len > 0 and (line[line.len - 1] == ' ' or line[line.len - 1] == '\r')) return failLine(number, line, "trailing whitespace");
        const indent = line.len - std.mem.trimStart(u8, line, " ").len;
        if (line.len == 0) continue;
        if (block_indent) |parent| {
            if (indent <= parent) return failLine(number, line, "an empty `|` block");
            block_indent = null;
        }
        if (indent % 2 != 0) return failLine(number, line, "an odd indent");
        if (std.mem.endsWith(u8, line, ": |")) block_indent = indent;
    }
}

fn failLine(number: usize, line: []const u8, what: []const u8) error{TestUnexpectedResult} {
    std.debug.print("line {d} has {s}: \"{s}\"\n", .{ number, what, line });
    return error.TestUnexpectedResult;
}
