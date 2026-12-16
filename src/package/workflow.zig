//! **Publish from GitHub** — the workflow a project gets so that pushing a tag
//! builds the game on every platform (docs/PACKAGING.md →
//! "Publish from GitHub").
//!
//! ```
//! <project>/.github/workflows/zigame-publish.yml
//! ```
//!
//! On every `v*` tag, one job per platform the engine pins a runtime for, each
//! on that platform's own runner so the platform tools are there (Inno Setup on
//! Windows, `hdiutil` on macOS, a version-pinned appimagetool on Linux):
//! download the zigame runtime by its pinned URL and check its pinned SHA-256,
//! set the game's version from the tag, `zigame build` with that platform's
//! artefacts, and attach them to the tag's GitHub Release. The workflow is
//! written from this engine's pin (`runtimes.zig`), so it builds with exactly
//! the runtimes a local cross build would use.
//!
//! The rules, each a test in `workflow_tests.zig`:
//!   * a platform the pin does not name gets no job — the file says so in a
//!     comment — and a pin that names none is refused (`NothingPinned`): jobs
//!     that could only fail are worse than no file;
//!   * the first line is `marker`; zigame rewrites the file only while it is
//!     there. A person who took the file over keeps it (`NotOurs`) unless the
//!     rewrite is forced;
//!   * nothing here publishes anything: pushing the tag is the person's.
//!
//! **Signing on the runners** (`sign` as ruled on 2026-09-27;
//! docs/PACKAGING.md → "Signing on GitHub"): the Windows job decodes a
//! base64 `.pfx` from the repository secret `ZIGAME_SIGN_PFX` into the
//! runner's temp folder, points `zigame signing set` at it with the password
//! left in `ZIGAME_SIGN_PASSWORD`, and lets `zigame build` sign — so D15's
//! order holds on CI exactly as locally (the single file signed after its
//! payload, the installer after ISCC) — then checks every executable with
//! `Get-AuthenticodeSignature`. The macOS job imports a Developer ID `.p12`
//! into a keychain of its own, stores a notarytool profile in it from the
//! Apple ID secrets, and `zigame build --mac-app` signs, notarises and
//! staples; `codesign --verify`, `stapler validate` and `spctl` check it. A
//! secret is only ever named (`secrets.X`), never written into the file; a
//! missing one fails its job with the `gh secret set` line to run.
const std = @import("std");
const runtimes = @import("runtimes.zig");
const name_mod = @import("name.zig");
const linux = @import("linux.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Target = runtimes.Target;

/// The file's first line; while it is there, the file is zigame's to rewrite.
pub const marker = "# Written by zigame (write_publish_workflow)";

/// Where the workflow goes in the project (`/`-separated, project-relative).
pub const relative_path = ".github/workflows/zigame-publish.yml";

/// The appimagetool the Linux job downloads: the one `make_appimage.sh` pins
/// (`linux.appimagetool_url`), a numbered release, not `continuous`.
pub const appimagetool_url = linux.appimagetool_url;

/// The SHA-256 the Linux job checks the download against (`linux.appimagetool_sha256`).
pub const appimagetool_sha256 = linux.appimagetool_sha256;

pub const Error = error{
    /// The engine pins no runtime for any platform, so no job could run.
    NothingPinned,
    /// A platform was asked for that the engine pins no runtime for.
    TargetNotPinned,
    /// The file is there and its first line is not `marker`: a person's own.
    NotOurs,
    /// The game's name has no characters a file name keeps.
    EmptyName,
};

/// Which platforms get a job, and which are left out for want of a runtime.
pub const Plan = struct {
    target_buffer: [std.enums.values(Target).len]Target = undefined,
    target_count: usize = 0,
    skipped_buffer: [std.enums.values(Target).len]Target = undefined,
    skipped_count: usize = 0,

    pub fn targets(self: *const Plan) []const Target {
        return self.target_buffer[0..self.target_count];
    }

    pub fn skipped(self: *const Plan) []const Target {
        return self.skipped_buffer[0..self.skipped_count];
    }
};

/// `requested` empty is every platform the pin names (the rest are skipped);
/// otherwise exactly those, each of which must be pinned.
pub fn plan(manifest: *const runtimes.Manifest, requested: []const Target) Error!Plan {
    var result: Plan = .{};
    for (std.enums.values(Target)) |target| {
        const wanted = requested.len == 0 or std.mem.indexOfScalar(Target, requested, target) != null;
        if (!wanted) continue;
        if (manifest.entry(target) == null) {
            if (requested.len > 0) return Error.TargetNotPinned;
            result.skipped_buffer[result.skipped_count] = target;
            result.skipped_count += 1;
            continue;
        }
        result.target_buffer[result.target_count] = target;
        result.target_count += 1;
    }
    if (result.target_count == 0) return Error.NothingPinned;
    return result;
}

pub const RenderFields = struct {
    /// The game's sanitised name (the packaging name rule).
    name: []const u8,
    manifest: *const runtimes.Manifest,
    plan: *const Plan,
    /// Sign the Windows and macOS builds from repository secrets.
    sign: bool = false,
};

/// The repository secrets the Windows job signs with.
pub const windows_secrets = [_][]const u8{ "ZIGAME_SIGN_PFX", "ZIGAME_SIGN_PASSWORD" };
/// The repository secrets the macOS job signs and notarises with.
pub const macos_secrets = [_][]const u8{ "ZIGAME_MAC_P12", "ZIGAME_MAC_P12_PASSWORD", "ZIGAME_NOTARY_APPLE_ID", "ZIGAME_NOTARY_TEAM_ID", "ZIGAME_NOTARY_PASSWORD" };
const both_secrets = windows_secrets ++ macos_secrets;

/// The secrets a signed workflow for `targets` reads (Linux signs nothing),
/// as static strings.
pub fn secretsFor(targets: []const Target) []const []const u8 {
    const windows = std.mem.indexOfScalar(Target, targets, .windows_x86_64) != null;
    const macos = std.mem.indexOfScalar(Target, targets, .macos_aarch64) != null;
    if (windows and macos) return &both_secrets;
    if (windows) return &windows_secrets;
    if (macos) return &macos_secrets;
    return &.{};
}

/// The workflow's text. Caller frees.
pub fn render(allocator: Allocator, fields: RenderFields) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;

    var skipped_lines: std.Io.Writer.Allocating = .init(allocator);
    defer skipped_lines.deinit();
    for (fields.plan.skipped()) |target| {
        try skipped_lines.writer.print("# Not built: {s} (engine {s} pins no zigame runtime for it; regenerate once one does).\n", .{ target.key(), fields.manifest.engine() });
    }
    var signing_lines: std.Io.Writer.Allocating = .init(allocator);
    defer signing_lines.deinit();
    const signs_windows = fields.sign and std.mem.indexOfScalar(Target, fields.plan.targets(), .windows_x86_64) != null;
    const signs_macos = fields.sign and std.mem.indexOfScalar(Target, fields.plan.targets(), .macos_aarch64) != null;
    if (signs_windows or signs_macos) {
        try signing_lines.writer.writeAll(signed_intro);
        if (signs_windows) try signing_lines.writer.writeAll(windows_secrets_help);
        if (signs_macos) try signing_lines.writer.writeAll(macos_secrets_help);
    } else {
        try signing_lines.writer.writeAll(unsigned_note);
    }
    try substitute(writer, header, &.{
        .{ "@ENGINE@", fields.manifest.engine() },
        .{ "@GAME@", fields.name },
        .{ "@SIGNING@", signing_lines.written() },
        .{ "@SKIPPED@", skipped_lines.written() },
    });

    var slug_buffer: [name_mod.max_len]u8 = undefined;
    const slug_text = linux.slugify(&slug_buffer, fields.name);
    const slug = if (slug_text.len > 0) slug_text else "game";
    for (fields.plan.targets()) |target| {
        const entry = fields.manifest.entry(target).?;
        try writer.writeByte('\n');
        const template = switch (target) {
            .windows_x86_64 => windows_job,
            .linux_x86_64 => linux_job,
            .macos_aarch64 => macos_job,
        };
        // Linux is never signed (D27 (3)); the other two only when asked.
        const signed = fields.sign and target != .linux_x86_64;
        const steps: SignSteps = if (!signed) .{} else switch (target) {
            .windows_x86_64 => windows_sign,
            .macos_aarch64 => macos_sign,
            .linux_x86_64 => unreachable,
        };
        try substitute(writer, template, &.{
            .{ "@URL@", entry.url },
            .{ "@SHA256@", entry.sha256 },
            .{ "@SLUG@", slug },
            .{ "@APPIMAGETOOL@", appimagetool_url },
            .{ "@APPIMAGETOOL_SHA256@", appimagetool_sha256 },
            .{ "@SIGN_SETUP@", steps.setup },
            .{ "@SIGN_ENV@", steps.build_env },
            .{ "@SIGN_CHECK@", steps.check },
            .{ "@SIGN_CLEANUP@", steps.cleanup },
        });
    }
    return out.toOwnedSlice();
}

/// Write `template` with every `@TOKEN@` replaced (a template is plain text,
/// so the braces GitHub's `${{ }}` needs stay as they are).
fn substitute(writer: *std.Io.Writer, template: []const u8, pairs: []const [2][]const u8) !void {
    var rest = template;
    while (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        try writer.writeAll(rest[0..at]);
        rest = rest[at..];
        for (pairs) |pair| {
            if (std.mem.startsWith(u8, rest, pair[0])) {
                try writer.writeAll(pair[1]);
                rest = rest[pair[0].len..];
                break;
            }
        } else {
            try writer.writeByte('@');
            rest = rest[1..];
        }
    }
    try writer.writeAll(rest);
}

pub const Options = struct {
    /// The game's name (the project's); put through the packaging name rule.
    name: []const u8,
    /// Platforms to build; empty is every pinned one.
    targets: []const Target = &.{},
    /// Replace a file whose first line is not `marker`.
    force: bool = false,
    /// Sign the Windows and macOS builds from repository secrets.
    sign: bool = false,
};

/// What `write` did. Owned by `allocator`.
pub const Written = struct {
    allocator: Allocator,
    /// Absolute path of the workflow file.
    path: []u8,
    targets: []Target,
    skipped: []Target,
    /// The file was not there before.
    created: bool,

    pub fn deinit(self: *Written) void {
        self.allocator.free(self.path);
        self.allocator.free(self.targets);
        self.allocator.free(self.skipped);
        self.* = undefined;
    }
};

/// Write `<project>/.github/workflows/zigame-publish.yml` (folders created).
pub fn write(allocator: Allocator, io: std.Io, project_dir: []const u8, manifest: *const runtimes.Manifest, options: Options) !Written {
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const name = name_mod.sanitize(&name_buffer, options.name);
    if (name.len == 0) return Error.EmptyName;
    var planned = try plan(manifest, options.targets);

    const path = try std.fs.path.join(allocator, &.{ project_dir, ".github", "workflows", "zigame-publish.yml" });
    errdefer allocator.free(path);
    const existing = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |other| return other,
    };
    defer if (existing) |bytes| allocator.free(bytes);
    if (existing) |bytes| {
        if (!std.mem.startsWith(u8, bytes, marker) and !options.force) return Error.NotOurs;
    }

    const text = try render(allocator, .{ .name = name, .manifest = manifest, .plan = &planned, .sign = options.sign });
    defer allocator.free(text);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });

    const targets = try allocator.dupe(Target, planned.targets());
    errdefer allocator.free(targets);
    return .{
        .allocator = allocator,
        .path = path,
        .targets = targets,
        .skipped = try allocator.dupe(Target, planned.skipped()),
        .created = existing == null,
    };
}

// ─── The templates ───────────────────────────────────────────────────────────
//
// Plain text with `@TOKEN@`s, so GitHub's own `${{ }}` needs no escaping. Every
// `run:` is a `|` block (no YAML quoting inside), every line is indented by
// twos, and the tests hold both.

const header =
    \\# Written by zigame (write_publish_workflow). "Publish from GitHub" for @GAME@, engine @ENGINE@.
    \\#
    \\# Push a tag and GitHub builds the game on every platform below, each on its
    \\# own runner with that platform's tools, and attaches the results to the
    \\# tag's GitHub Release:
    \\#
    \\#   git tag v1.0.0 && git push origin v1.0.0
    \\#
    \\# Each job downloads the zigame runtime engine @ENGINE@ pins for its platform
    \\# and checks its sha256 before running it; the game's version is the tag's.
    \\@SIGNING@#
    \\# Regenerate it after an engine upgrade with `zigame publish-workflow .` (or
    \\# /publish -> "Publish from GitHub" in the editor). zigame rewrites this
    \\# file only while its first line is the one above; change that line to keep
    \\# your own edits.
    \\@SKIPPED@
    \\name: zigame publish
    \\
    \\on:
    \\  push:
    \\    tags: ["v*"]
    \\
    \\permissions:
    \\  contents: write
    \\
    \\env:
    \\  GAME: "@GAME@"
    \\
    \\jobs:
    \\  release:
    \\    name: release
    \\    runs-on: ubuntu-latest
    \\    steps:
    \\      - name: Make the release for this tag
    \\        shell: bash
    \\        env:
    \\          GH_TOKEN: ${{ github.token }}
    \\        run: |
    \\          gh release view "$GITHUB_REF_NAME" --repo "$GITHUB_REPOSITORY" > /dev/null 2>&1 \
    \\            || gh release create "$GITHUB_REF_NAME" --repo "$GITHUB_REPOSITORY" --title "$GAME $GITHUB_REF_NAME" --generate-notes
    \\
;

const windows_job =
    \\  windows-x86_64:
    \\    name: windows-x86_64
    \\    needs: release
    \\    runs-on: windows-latest
    \\    steps:
    \\      - uses: actions/checkout@v4
    \\
    \\      - name: The zigame runtime (pinned by sha256)
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          mkdir -p "$RUNNER_TEMP/zigame"
    \\          curl -fsSL --retry 3 -o "$RUNNER_TEMP/zigame/zigame.exe" "@URL@"
    \\          (cd "$RUNNER_TEMP/zigame" && echo "@SHA256@  zigame.exe" | sha256sum -c -)
    \\
    \\      - name: Inno Setup 6
    \\        shell: pwsh
    \\        run: |
    \\          if (-not (Test-Path "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe")) { choco install innosetup --no-progress -y }
    \\
    \\@SIGN_SETUP@      - name: Build (single file + installer)
    \\        shell: bash
    \\@SIGN_ENV@        run: |
    \\          set -euo pipefail
    \\          ZIGAME="$RUNNER_TEMP/zigame/zigame.exe"
    \\          "$ZIGAME" metadata . set "{\"version\":\"${GITHUB_REF_NAME#v}\"}"
    \\          "$ZIGAME" build . --out "$RUNNER_TEMP/dist" --name "$GAME" --single-file --installer
    \\
    \\@SIGN_CHECK@      - name: Attach to the release
    \\        shell: bash
    \\        env:
    \\          GH_TOKEN: ${{ github.token }}
    \\        run: |
    \\          set -euo pipefail
    \\          VERSION="${GITHUB_REF_NAME#v}"
    \\          BASE="${GAME// /_}-$VERSION"
    \\          DIST="$RUNNER_TEMP/dist"
    \\          UP="$RUNNER_TEMP/upload"
    \\          mkdir -p "$UP"
    \\          cp "$DIST/$GAME-single/$GAME.exe" "$UP/$BASE-windows-x86_64.exe"
    \\          cp "$DIST/$GAME-setup.exe" "$UP/$BASE-windows-x86_64-setup.exe"
    \\          (cd "$DIST" && 7z a -tzip "$UP/$BASE-windows-x86_64.zip" "$GAME" > /dev/null)
    \\          gh release upload "$GITHUB_REF_NAME" "$UP"/* --repo "$GITHUB_REPOSITORY" --clobber
    \\@SIGN_CLEANUP@
;

const linux_job =
    \\  linux-x86_64:
    \\    name: linux-x86_64
    \\    needs: release
    \\    # A Linux bundle carries no libc: build on the oldest hosted runner.
    \\    runs-on: ubuntu-22.04
    \\    env:
    \\      # appimagetool is an AppImage itself, and the runner has no FUSE 2.
    \\      APPIMAGE_EXTRACT_AND_RUN: "1"
    \\    steps:
    \\      - uses: actions/checkout@v4
    \\
    \\      - name: The zigame runtime (pinned by sha256)
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          mkdir -p "$RUNNER_TEMP/zigame"
    \\          curl -fsSL --retry 3 -o "$RUNNER_TEMP/zigame/zigame" "@URL@"
    \\          (cd "$RUNNER_TEMP/zigame" && echo "@SHA256@  zigame" | sha256sum -c -)
    \\          chmod +x "$RUNNER_TEMP/zigame/zigame"
    \\
    \\      - name: appimagetool
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          mkdir -p "$RUNNER_TEMP/tools"
    \\          curl -fsSL --retry 3 -o "$RUNNER_TEMP/tools/appimagetool" "@APPIMAGETOOL@"
    \\          (cd "$RUNNER_TEMP/tools" && echo "@APPIMAGETOOL_SHA256@  appimagetool" | sha256sum -c -)
    \\          chmod +x "$RUNNER_TEMP/tools/appimagetool"
    \\          echo "$RUNNER_TEMP/tools" >> "$GITHUB_PATH"
    \\
    \\      - name: Build (tarball + AppImage)
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          ZIGAME="$RUNNER_TEMP/zigame/zigame"
    \\          "$ZIGAME" metadata . set "{\"version\":\"${GITHUB_REF_NAME#v}\"}"
    \\          "$ZIGAME" build . --out "$RUNNER_TEMP/dist" --name "$GAME" --targz
    \\
    \\      - name: Attach to the release
    \\        shell: bash
    \\        env:
    \\          GH_TOKEN: ${{ github.token }}
    \\        run: |
    \\          set -euo pipefail
    \\          VERSION="${GITHUB_REF_NAME#v}"
    \\          BASE="${GAME// /_}-$VERSION"
    \\          DIST="$RUNNER_TEMP/dist"
    \\          UP="$RUNNER_TEMP/upload"
    \\          mkdir -p "$UP"
    \\          cp "$DIST/$GAME-linux-x86_64.tar.gz" "$UP/$BASE-linux-x86_64.tar.gz"
    \\          cp "$DIST/@SLUG@-$VERSION-x86_64.AppImage" "$UP/$BASE-linux-x86_64.AppImage"
    \\          gh release upload "$GITHUB_REF_NAME" "$UP"/* --repo "$GITHUB_REPOSITORY" --clobber
    \\
;

const macos_job =
    \\  macos-aarch64:
    \\    name: macos-aarch64
    \\    needs: release
    \\    runs-on: macos-latest
    \\    steps:
    \\      - uses: actions/checkout@v4
    \\
    \\      - name: The zigame runtime (pinned by sha256)
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          mkdir -p "$RUNNER_TEMP/zigame"
    \\          curl -fsSL --retry 3 -o "$RUNNER_TEMP/zigame/zigame" "@URL@"
    \\          (cd "$RUNNER_TEMP/zigame" && echo "@SHA256@  zigame" | shasum -a 256 -c -)
    \\          chmod +x "$RUNNER_TEMP/zigame/zigame"
    \\
    \\@SIGN_SETUP@      - name: Build (.app + .dmg)
    \\        shell: bash
    \\@SIGN_ENV@        run: |
    \\          set -euo pipefail
    \\          ZIGAME="$RUNNER_TEMP/zigame/zigame"
    \\          "$ZIGAME" metadata . set "{\"version\":\"${GITHUB_REF_NAME#v}\"}"
    \\          "$ZIGAME" build . --out "$RUNNER_TEMP/dist" --name "$GAME" --mac-app
    \\
    \\@SIGN_CHECK@      - name: Attach to the release
    \\        shell: bash
    \\        env:
    \\          GH_TOKEN: ${{ github.token }}
    \\        run: |
    \\          set -euo pipefail
    \\          VERSION="${GITHUB_REF_NAME#v}"
    \\          BASE="${GAME// /_}-$VERSION"
    \\          DIST="$RUNNER_TEMP/dist"
    \\          UP="$RUNNER_TEMP/upload"
    \\          mkdir -p "$UP"
    \\          cp "$DIST/$GAME-$VERSION.dmg" "$UP/$BASE-macos-aarch64.dmg"
    \\          (cd "$DIST" && ditto -c -k --keepParent "$GAME.app" "$UP/$BASE-macos-aarch64.zip")
    \\          gh release upload "$GITHUB_REF_NAME" "$UP"/* --repo "$GITHUB_REPOSITORY" --clobber
    \\@SIGN_CLEANUP@
;

// ─── Signing on the runners (`sign`) ─────────────────────────────────────────
//
// Each piece drops into a job at its `@SIGN_…@` token: `setup` before the
// build step (it ends in a blank line), `build_env` as the build step's `env`,
// `check` between the build and the upload (a blank line after it), `cleanup`
// after the upload (a blank line before it). Unsigned, every token is empty
// and the job is byte for byte what it was.

const SignSteps = struct {
    setup: []const u8 = "",
    build_env: []const u8 = "",
    check: []const u8 = "",
    cleanup: []const u8 = "",
};

const unsigned_note =
    \\# The builds are unsigned: SmartScreen warns once on Windows and Gatekeeper
    \\# quarantines the macOS download (docs/PACKAGING.md). Regenerate it with
    \\# --sign to sign them from repository secrets.
    \\
;

const signed_intro =
    \\# The Windows and macOS builds are signed on the runner from repository
    \\# secrets you set once with the GitHub CLI; this file only names them, and
    \\# a job whose secret is missing stops and says which (docs/PACKAGING.md ->
    \\# "Signing on GitHub"). Run these yourself; never paste a secret into a chat:
    \\#
    \\
;

const windows_secrets_help =
    \\#   Windows, a .pfx (PowerShell):
    \\#     [Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\certs\studio.pfx")) | gh secret set ZIGAME_SIGN_PFX
    \\#     gh secret set ZIGAME_SIGN_PASSWORD      # asks for the .pfx password
    \\#   (bash: base64 -w0 studio.pfx | gh secret set ZIGAME_SIGN_PFX)
    \\
;

const macos_secrets_help =
    \\#   macOS, a Developer ID Application certificate exported as a .p12:
    \\#     base64 -i DeveloperID.p12 | gh secret set ZIGAME_MAC_P12
    \\#     gh secret set ZIGAME_MAC_P12_PASSWORD   # the .p12's export password
    \\#     gh secret set ZIGAME_NOTARY_APPLE_ID    # your Apple Account email
    \\#     gh secret set ZIGAME_NOTARY_TEAM_ID     # the 10-character team id
    \\#     gh secret set ZIGAME_NOTARY_PASSWORD    # an app-specific password
    \\
;

const windows_sign: SignSteps = .{
    .setup =
    \\      - name: signtool on PATH
    \\        shell: pwsh
    \\        run: |
    \\          $tool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\signtool.exe" | Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
    \\          if (-not $tool) { throw "signtool.exe is not in this runner's Windows SDK" }
    \\          Add-Content -Path $env:GITHUB_PATH -Value $tool.DirectoryName
    \\
    \\      - name: The signing certificate (repository secrets)
    \\        shell: bash
    \\        env:
    \\          ZIGAME_SIGN_PFX: ${{ secrets.ZIGAME_SIGN_PFX }}
    \\          ZIGAME_SIGN_PASSWORD: ${{ secrets.ZIGAME_SIGN_PASSWORD }}
    \\        run: |
    \\          set -euo pipefail
    \\          for name in ZIGAME_SIGN_PFX ZIGAME_SIGN_PASSWORD; do
    \\            if [ -z "${!name}" ]; then
    \\              echo "::error::the repository secret $name is not set: gh secret set $name (docs/PACKAGING.md, Signing on GitHub)"
    \\              exit 1
    \\            fi
    \\          done
    \\          SIGN_DIR="$(cygpath -m "$RUNNER_TEMP")/zigame-sign"
    \\          mkdir -p "$SIGN_DIR"
    \\          printf '%s' "$ZIGAME_SIGN_PFX" | base64 -d > "$SIGN_DIR/signing.pfx"
    \\          "$RUNNER_TEMP/zigame/zigame.exe" signing set "{\"windows\":{\"pfx\":\"$SIGN_DIR/signing.pfx\",\"pfx_password_env\":\"ZIGAME_SIGN_PASSWORD\"}}"
    \\
    \\
    ,
    .build_env =
    \\        env:
    \\          ZIGAME_SIGN_PASSWORD: ${{ secrets.ZIGAME_SIGN_PASSWORD }}
    \\
    ,
    .check =
    \\      - name: Check the signatures
    \\        shell: pwsh
    \\        run: |
    \\          $dist = Join-Path $env:RUNNER_TEMP 'dist'
    \\          foreach ($file in @("$dist\$env:GAME\$env:GAME.exe", "$dist\$env:GAME-single\$env:GAME.exe", "$dist\$env:GAME-setup.exe")) {
    \\            $signature = Get-AuthenticodeSignature -LiteralPath $file
    \\            Write-Output "$($signature.Status): $file"
    \\            if ($signature.Status -eq 'NotSigned' -or $signature.Status -eq 'HashMismatch') { throw "not signed: $file" }
    \\          }
    \\
    \\
    ,
    .cleanup =
    \\
    \\      - name: Remove the signing certificate
    \\        if: always()
    \\        shell: bash
    \\        run: |
    \\          rm -rf "$(cygpath -m "$RUNNER_TEMP")/zigame-sign"
    \\
    ,
};

const macos_sign: SignSteps = .{
    .setup =
    \\      - name: The Developer ID and the notary profile (repository secrets)
    \\        shell: bash
    \\        env:
    \\          ZIGAME_MAC_P12: ${{ secrets.ZIGAME_MAC_P12 }}
    \\          ZIGAME_MAC_P12_PASSWORD: ${{ secrets.ZIGAME_MAC_P12_PASSWORD }}
    \\          ZIGAME_NOTARY_APPLE_ID: ${{ secrets.ZIGAME_NOTARY_APPLE_ID }}
    \\          ZIGAME_NOTARY_TEAM_ID: ${{ secrets.ZIGAME_NOTARY_TEAM_ID }}
    \\          ZIGAME_NOTARY_PASSWORD: ${{ secrets.ZIGAME_NOTARY_PASSWORD }}
    \\        run: |
    \\          set -euo pipefail
    \\          for name in ZIGAME_MAC_P12 ZIGAME_MAC_P12_PASSWORD ZIGAME_NOTARY_APPLE_ID ZIGAME_NOTARY_TEAM_ID ZIGAME_NOTARY_PASSWORD; do
    \\            if [ -z "${!name}" ]; then
    \\              echo "::error::the repository secret $name is not set: gh secret set $name (docs/PACKAGING.md, Signing on GitHub)"
    \\              exit 1
    \\            fi
    \\          done
    \\          KEYCHAIN="$RUNNER_TEMP/zigame-sign.keychain-db"
    \\          KEYCHAIN_PASSWORD="$(uuidgen)"
    \\          security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    \\          security set-keychain-settings -lut 21600 "$KEYCHAIN"
    \\          security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
    \\          printf '%s' "$ZIGAME_MAC_P12" | base64 --decode > "$RUNNER_TEMP/zigame-sign.p12"
    \\          security import "$RUNNER_TEMP/zigame-sign.p12" -k "$KEYCHAIN" -P "$ZIGAME_MAC_P12_PASSWORD" -f pkcs12 -T /usr/bin/codesign
    \\          rm -f "$RUNNER_TEMP/zigame-sign.p12"
    \\          security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null
    \\          security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
    \\          IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | awk '/Developer ID Application/ { print $2; exit }')"
    \\          if [ -z "$IDENTITY" ]; then
    \\            echo "::error::ZIGAME_MAC_P12 holds no Developer ID Application certificate"
    \\            exit 1
    \\          fi
    \\          xcrun notarytool store-credentials zigame-notary --apple-id "$ZIGAME_NOTARY_APPLE_ID" --team-id "$ZIGAME_NOTARY_TEAM_ID" --password "$ZIGAME_NOTARY_PASSWORD" --keychain "$KEYCHAIN"
    \\          "$RUNNER_TEMP/zigame/zigame" signing set "{\"macos\":{\"identity\":\"$IDENTITY\",\"notary_profile\":\"zigame-notary\",\"notary_keychain\":\"$KEYCHAIN\"}}"
    \\
    \\
    ,
    .check =
    \\      - name: Check the signature
    \\        shell: bash
    \\        run: |
    \\          set -euo pipefail
    \\          APP="$RUNNER_TEMP/dist/$GAME.app"
    \\          codesign --verify --strict --verbose=2 "$APP"
    \\          xcrun stapler validate "$APP"
    \\          spctl --assess --type execute --verbose "$APP"
    \\
    \\
    ,
    .cleanup =
    \\
    \\      - name: Remove the signing keychain
    \\        if: always()
    \\        shell: bash
    \\        run: |
    \\          security delete-keychain "$RUNNER_TEMP/zigame-sign.keychain-db" || true
    \\
    ,
};
