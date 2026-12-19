//! The ops contract's types for releasing a game: "Publish from GitHub", a release and its
//! artefacts, the plan, the upload, connecting itch.io.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Error = api.Error;

/// `write_publish_workflow`'s request ("Publish from GitHub",
/// docs/PACKAGING.md).
pub const PublishWorkflowRequest = struct {
    /// Platform keys to build (`windows-x86_64`, `linux-x86_64`,
    /// `macos-aarch64`); empty is every platform the engine pins a runtime for.
    targets: []const []const u8 = &.{},
    /// Replace a workflow file zigame did not write (the CLI's `--force`; the
    /// MCP tool never passes it: a person's own workflow is theirs).
    force: bool = false,
    /// Sign the Windows and macOS builds on the runners from repository
    /// secrets the person sets (`--sign`; D27 as amended 2026-09-27,
    /// docs/PACKAGING.md → "Signing on GitHub").
    sign: bool = false,
};

/// `write_publish_workflow`'s answer. Free with `Session.freePublishWorkflow`.
pub const PublishWorkflowResult = struct {
    /// Project-relative: `.github/workflows/zigame-publish.yml`.
    path: []const u8,
    /// The platforms it builds, one job each (static strings).
    targets: []const []const u8,
    /// Platforms left out: this engine pins no runtime for them.
    skipped: []const []const u8,
    /// The file was not there before.
    created: bool,
    /// The `edit:` checkpoint's sha, or "" (nothing changed, or no git).
    commit: []const u8,
    files_changed: u32,
    /// Why the checkpoint failed; the file is written either way.
    checkpoint_error: ?Error = null,
    /// With `sign`: the repository secrets the workflow reads, each for the
    /// person to set with `gh secret set <NAME>` (static strings; empty
    /// without `sign`). Never their values.
    secrets: []const []const u8 = &.{},
};

// ─── Publishing (docs/PACKAGING.md → "Publishing from the editor") ─────
//
// `/publish`, `zigame publish` and the `publish` tool are one op: bump the
// version through the metadata op, write the changelog, make ONE `edit:
// Release <v>` checkpoint, build every target into `dist/releases/<v>/`, tag
// `v<v>`. The upload is a separate op and the PERSON's: it publishes
// outside the machine, so it is in `forbidden_tool_names` and never proxied
// to another thread (`mailbox.zig`) — and so is `connect_itch`, which
// installs butler and logs it in (D25 as amended 2026-09-27).

/// How `publish` moves the version before it builds.
pub const PublishBump = @import("../../package/publish_version.zig").Bump;

/// What a publish builds (`windows`, `installer`, `linux`, `macos`).
pub const PublishTarget = @import("../../project/publish_settings.zig").Target;

/// `publish` / `plan_publish`: the bump, or an explicit version instead.
pub const PublishRequest = struct {
    bump: PublishBump = .none,
    /// An explicit version ("1.2.0"), which wins over `bump`.
    version: ?[]const u8 = null,
};

/// What one file (or folder) of a release is.
pub const PublishArtefactKind = enum {
    /// The game as ONE executable (`<Name>-single/<Name>.exe`).
    single_file,
    /// The folder bundle the rest are made from.
    folder,
    /// A `.zip` of the folder bundle, for a share.
    share_zip,
    /// The signed `latest.json`.
    update_manifest,
    /// The artefact `latest.json` names.
    update_artefact,
    /// The Inno Setup script (the installer target).
    installer_script,
    /// `<Name>-setup.exe`, when ISCC was found and ran.
    installer,
    /// The Linux `.tar.gz`.
    tarball,
    /// The AppImage, when appimagetool was found and ran.
    appimage,
    /// The macOS `.app`.
    app,
    /// The `.dmg`, when hdiutil was found and ran (on a Mac).
    dmg,
    /// This release's `CHANGELOG.md`.
    changelog,
    /// The browser build zipped with `index.html` at its root (the Web target):
    /// what itch.io's HTML5 player takes.
    web_zip,
};

/// One artefact of a release.
pub const PublishArtefact = struct {
    kind: PublishArtefactKind,
    /// The target it belongs to; null for the release's own files.
    target: ?PublishTarget = null,
    /// Absolute path.
    path: []const u8,
    /// Bytes (for a folder: every file under it).
    size: u64,
    /// Hex SHA-256 of a file; "" for a folder.
    sha256: []const u8 = "",
    /// What `upload_release` pushes to its target's channel (one per target).
    uploads: bool = false,
    /// What code signing did to the executable this artefact is or carries:
    /// the folder's launcher, the single file, the setup exe, the
    /// `.app` — and the zip, update or `.dmg` made from a signed one. Null
    /// when signing does not apply (a Linux build, the manifest, the changelog).
    signing: ?PublishSigned = null,
    /// Signed with what, or why not, in `package/signing.zig`'s own words
    /// ("" when `signing` is null).
    signing_note: []const u8 = "",
};

/// Whether a release artefact is code-signed (docs/PACKAGING.md →
/// "Signing and what players see") — `package/signing.zig`'s `Outcome`.
pub const PublishSigned = enum {
    /// Signed (Windows), or signed without notarising (macOS).
    signed,
    /// Signed, notarised and stapled (macOS).
    notarized,
    /// Not signed; the note says why (not set up, or not possible here).
    unsigned,
};

/// A target the release did not build, and why.
pub const PublishSkip = struct {
    target: PublishTarget,
    reason: []const u8,
};

/// `publish`'s answer. Owns an arena; free with `deinit`.
pub const PublishReport = struct {
    arena: *std.heap.ArenaAllocator,
    /// The sanitised game name the files carry.
    name: []const u8,
    version: []const u8,
    /// The release before this one ("" for the first).
    previous_version: []const u8,
    /// `v<version>`, or "" when the project has no git.
    tag: []const u8,
    /// The release checkpoint's sha, or "" (no git, or nothing to commit).
    checkpoint: []const u8,
    /// Absolute `<project>/dist/releases/<version>`.
    folder: []const u8,
    /// The changelog's lines, oldest first.
    changelog: []const []const u8,
    /// The launcher shipped for this machine's own target, and its build mode
    /// ("ReleaseFast", "Debug", or "supplied" for a runtime handed in).
    launcher: []const u8,
    launcher_mode: []const u8,
    artefacts: []const PublishArtefact,
    skipped: []const PublishSkip,
    /// Things worth a line (a Debug launcher, no git, no updater).
    warnings: []const []const u8,

    pub fn deinit(self: *PublishReport) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// Whether butler can upload, and if not, the first thing missing.
pub const ButlerState = enum { ready, not_installed, not_logged_in, no_itch_target };

/// One target as `plan_publish` sees it.
pub const PublishTargetPlan = struct {
    target: PublishTarget,
    /// The launcher it would ship; "" when there is none.
    launcher: []const u8,
    /// Why it cannot be built; "" when it can.
    reason: []const u8,
    /// What building it does first ("" when nothing): downloading the pinned
    /// runtime of another platform.
    note: []const u8 = "",
    /// The itch.io channel it is pushed to.
    channel: []const u8,
};

/// `plan_publish`'s answer: what a publish with this request WOULD do, and
/// what would refuse it. Owns an arena; free with `deinit`.
pub const PublishPlan = struct {
    arena: *std.heap.ArenaAllocator,
    name: []const u8,
    /// project.json's version now.
    current_version: []const u8,
    /// The newest released version (a `v<version>` tag; "" before the first).
    last_release: []const u8,
    /// The version this request publishes.
    version: []const u8,
    /// What each bump would give.
    next_patch: []const u8,
    next_minor: []const u8,
    next_major: []const u8,
    /// The bump the sheet preselects: `none` when the current version is
    /// unreleased and newer than the last release, `patch` otherwise.
    suggested_bump: PublishBump,
    /// The changelog this release would carry, oldest first.
    changelog: []const []const u8,
    /// The targets `publish.targets` builds, in its order.
    targets: []const PublishTargetPlan,
    /// Every other target, with whether this machine could build it — what
    /// the sheet offers as toggles that are off.
    others: []const PublishTargetPlan,
    /// The icon (project-relative), and why it cannot be used ("" when it can).
    icon: []const u8,
    icon_problem: []const u8,
    update_url: []const u8,
    has_update_key: bool,
    itch: []const u8,
    butler: ButlerState,
    /// Where butler is ("" when it is not found).
    butler_path: []const u8,
    /// What to do about `butler`, in a person's words ("" when ready).
    butler_message: []const u8,
    /// Why this publish would be refused; empty when it would go ahead.
    problems: []const []const u8,
    /// Absolute folder this version's release goes in.
    folder: []const u8,
    /// A release of `current_version` is built on disk (Upload can push it).
    released: bool,

    pub fn deinit(self: *PublishPlan) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// `upload_release`: which release, and which butler.
pub const UploadRequest = struct {
    /// The release to push; null is project.json's version.
    version: ?[]const u8 = null,
    /// butler's path; null finds it (`ZIGAME_BUTLER`, then PATH).
    butler: ?[]const u8 = null,
};

/// One `butler push`.
pub const UploadPush = struct {
    target: PublishTarget,
    channel: []const u8,
    file: []const u8,
    /// The whole command line, butler first.
    argv: []const []const u8,
    ok: bool,
    exit_code: ?u32,
    /// The end of what butler printed (its error, when it failed).
    output: []const u8,
    /// The build itch.io made for it (butler's `buildCreated` / `result`
    /// with `--json`); null when butler named none.
    build_id: ?u64 = null,
};

/// `connect_itch`: butler installed when it is missing (from itch.io, checked,
/// into the engine's per-user tools folder — never onto PATH) and logged in.
/// The person's only, like the upload (D25 as amended 2026-09-27).
pub const ConnectRequest = struct {
    /// butler's path; null finds it (`--butler`, `ZIGAME_BUTLER`, PATH, the
    /// tools folder).
    butler: ?[]const u8 = null,
    /// Run `butler login` when it is not logged in.
    login: bool = true,
    /// butler's login talks to the person's terminal (the CLI door): its
    /// link, its browser, and on Linux/macOS the terminal it insists on.
    /// Otherwise its output is read and the call waits for butler to end,
    /// which it does once it has written the key.
    terminal: bool = false,
};

/// `connect_itch`'s answer. Owns an arena; free with `deinit`.
pub const ConnectReport = struct {
    arena: *std.heap.ArenaAllocator,
    /// butler's path ("" when there is none).
    butler_path: []const u8,
    /// This call installed it.
    installed: bool,
    /// The installed version, and how it was checked ("" unless installed).
    version: []const u8,
    proof: []const u8,
    /// butler can push now (a login's key, or `BUTLER_API_KEY`).
    logged_in: bool,
    /// The login link butler printed ("" when there was no login, or it was
    /// the terminal's).
    login_link: []const u8,
    /// Why it stopped short, in a person's words ("" when connected).
    problem: []const u8,

    /// Installed and logged in.
    pub fn ok(self: *const ConnectReport) bool {
        return self.problem.len == 0 and self.logged_in;
    }

    pub fn deinit(self: *ConnectReport) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// `upload_release`'s answer. Owns an arena; free with `deinit`.
pub const UploadReport = struct {
    arena: *std.heap.ArenaAllocator,
    version: []const u8,
    /// The itch.io page (`user/game`).
    itch: []const u8,
    pushes: []const UploadPush,

    /// Every push went through.
    pub fn ok(self: *const UploadReport) bool {
        for (self.pushes) |push| {
            if (!push.ok) return false;
        }
        return self.pushes.len > 0;
    }

    pub fn deinit(self: *UploadReport) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// What a publish or an upload can refuse, named so the sheet can say why.
pub const PublishError = Error || error{
    /// `check` reports errors; the build would ship a broken game.
    ProjectInvalid,
    /// The version is not newer than the last release: installed copies would
    /// never take it (`update.isNewer`).
    VersionNotNewer,
    /// `v<version>` exists: bump the version.
    AlreadyReleased,
    /// An update URL is set and `.zigame/update-key.secret` is missing.
    NoSigningKey,
    /// No target can be built on this machine.
    NothingToBuild,
    /// No release of that version is on disk to upload.
    NoRelease,
    /// butler is not installed (not on PATH, not `ZIGAME_BUTLER`).
    ButlerMissing,
    /// butler is not logged in (`butler login`, or `BUTLER_API_KEY`).
    NotLoggedIn,
    /// No itch.io page (`publish.itch`) is set.
    NoItchTarget,
    /// The person's signing setup could not sign what the release built
    /// — or is there and broken — so the build stopped and nothing was
    /// published. The tool's own words are in the log and in
    /// `Session.publish_failure`.
    SigningFailed,
};
