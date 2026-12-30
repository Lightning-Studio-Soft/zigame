//! **`/publish`: one op builds a release, and the upload is the person's**
//! (docs/PACKAGING.md → "Publishing from the editor").
//!
//! Six ops, wired into the `Session`'s vtable by `ops.zig`:
//!
//! * `get_publish_settings` / `set_publish_settings` — `project.json` →
//!   `publish` (`project/publish_settings.zig`), like every other settings
//!   block;
//! * `plan_publish` — what a publish WOULD do: the version, the changelog, the
//!   targets and their launchers, the icon, the update key, butler's state,
//!   and the problems that would refuse it. The `/publish` sheet draws it;
//! * `publish` — the release, in this order, so that a refusal writes nothing
//!   and a failed build leaves a checkpoint a retry can build again:
//!     1. refuse while playing, a version that is not newer than the last
//!        release (installed copies would never take it), a version already
//!        released, a project `check` refuses, an update URL with no signing
//!        key, a code-signing setup that is there and broken, and a
//!        machine that can build none of the targets;
//!     2. bump `project.json`'s version THROUGH `set_metadata_settings` (the
//!        validated manifest stays the one source), prepend this release's
//!        changelog to `CHANGELOG.md`, make sure `.gitignore` ignores `dist/`;
//!     3. ONE `edit: Release <version>` checkpoint;
//!     4. build every target into `dist/releases/<version>/<os>/` through
//!        `package.bundle.build` and the platform packagers, plus a share
//!        `.zip` per operating system and `release.json`, the manifest of what
//!        was built (what the upload reads). Every executable is code-signed
//!        with the person's own setup (`Session.signingSetup()`) — after
//!        the payload is appended and before the update names it, the
//!        `.app` before hdiutil packs it, the setup exe after ISCC makes it —
//!        and each artefact says signed, or unsigned and why. A signing
//!        failure stops here: the release folder is removed, no tag is made,
//!        and the tool's own words are kept in `Session.publish_failure`;
//!     5. tag the checkpoint `v<version>` (`v1.0.1`) — what GitHub releases
//!        and the D26 workflow build on, and not `v/<slug>`, which is a
//!        person's named version in `/history`.
//! * `upload_release` — `butler push … --json` for each target's uploadable
//!   artefact, with the person's own butler and credentials
//!   (`package/publish_butler.zig`), each push's progress and build number
//!   read from butler's JSON lines (`UploadJob`, which the sheet steps once a
//!   frame). **Never an MCP tool** (`api.forbidden_tool_names`) and never
//!   proxied to another thread (`mailbox.zig`): it publishes outside the
//!   machine.
//! * `connect_itch` — Connect itch.io (D25 as amended 2026-09-27): butler
//!   installed from itch.io's broth when none is found, checked (Authenticode
//!   by itch corp. on Windows, a pinned SHA-256 elsewhere) into the per-user
//!   tools folder and never onto PATH (`installButler`,
//!   `package/butler_install.zig`), then `butler login` (`startLogin` /
//!   `LoginWatch` for the sheet, the terminal for the CLI). The person's, like
//!   the upload: forbidden as a tool, absent from the mailbox.
//!
//! **The launcher.** A release ships the running executable for this
//! machine's own operating system, exactly as `zigame build` does — so the
//! editor a person uses (a ReleaseFast build) ships a ReleaseFast game, and a
//! Debug editor ships a Debug one and the report says so. Another operating
//! system's target ships the runtime this engine pins for it (`package/runtimes.zig`): from the per-user cache, downloaded and verified
//! when missing; with none pinned, the target is skipped with the reason.
//! `Host.runtimes` hands launchers in directly (tests). The platform tools
//! (ISCC, appimagetool, hdiutil) finish an artefact where they are found.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const history_mod = @import("../history/history.zig");
const publish_settings = @import("../project/publish_settings.zig");
const manifest_mod = @import("../project/manifest.zig");
const validate_mod = @import("../project/validate.zig");
const carried_files = @import("../project/carried_files.zig");
const history_keys_check = @import("../project/history_keys_check.zig");
const private_files = @import("../project/private_files.zig");
const icon_mod = @import("../project/icon.zig");
const bundle = @import("../package/bundle.zig");
const update = @import("../package/update.zig");
const sign = @import("../package/manifest_sign.zig");
const inno = @import("../package/inno.zig");
const linux_package = @import("../package/linux.zig");
const mac_app = @import("../package/mac_app.zig");
const name_mod = @import("../package/name.zig");
const pe_signature = @import("../package/pe_signature.zig");
const publish_version = @import("../package/publish_version.zig");
const publish_changelog = @import("../package/publish_changelog.zig");
const publish_zip = @import("../package/publish_zip.zig");
const butler = @import("../package/publish_butler.zig");
const butler_install = @import("../package/butler_install.zig");
const runtimes = @import("../package/runtimes.zig");
const platform_tools = @import("../package/platform_tools.zig");
const signing = @import("../package/signing.zig");
const web = @import("../package/web.zig");
const native_compiler = @import("../native/compiler.zig");
const child_run = @import("../util/child_run.zig");
const log = @import("../util/log.zig").scoped(.publish);
const shell_word = @import("../util/shell_word.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Target = publish_settings.Target;

/// Where releases go, project-relative: git-ignored by the first publish.
pub const releases_dir = "dist/releases";
/// A release's tag is `v<version>` (`v1.0.1`): what GitHub releases and the
/// D26 workflow's `tags: ["v*"]` build on. `/history`'s named versions live
/// under `v/<slug>` — a ref namespace no release tag enters (a version never
/// starts with `/`), and GitHub's `*` never crosses a `/`, so naming a version
/// never starts a build.
pub const release_tag_prefix = "v";
/// The manifest of what a release built, inside its folder.
pub const release_file = "release.json";
/// The line `.gitignore` gains so a release is never committed.
pub const gitignore_line = "dist/";
/// Most checkpoints the changelog walk reads.
pub const max_history = 2000;

/// A launcher for one operating system, handed in rather than copied from the
/// running executable: the cross-platform stream's fetched runtimes, or
/// a test's stand-in.
pub const Runtime = struct {
    /// Any target of the operating system it runs on (`installer` and
    /// `windows` share one).
    target: Target,
    /// Absolute path of the launcher executable.
    path: []const u8,
};

/// **The machine a publish runs on** — the `Session`'s seam
/// (`Session.publish_host`). The defaults are the real machine; a test hands
/// in its own PATH/HOME, a stand-in launcher, and no PE customisation.
pub const Host = struct {
    /// Where butler and its login are looked for; null reads the process
    /// environment (`PATH`, `ZIGAME_BUTLER`, `BUTLER_API_KEY`, the home).
    env: ?butler.Env = null,
    /// This machine's own launcher; null is the running executable.
    launcher: ?[]const u8 = null,
    /// Where the running executable is, when `launcher` is null; null asks
    /// the system. A launcher from here is still this binary's own (its
    /// build mode is reported), but a test names a stand-in: a Debug test
    /// binary is hundreds of megabytes to bundle.
    own_executable: ?[]const u8 = null,
    /// Launchers for other operating systems (and overrides for this one).
    runtimes: []const Runtime = &.{},
    /// Stamp the Windows launcher's icon and version resources (a real PE
    /// only; a test's stand-in is not one).
    customize_windows_executable: bool = true,
    /// How the share zip stores its files.
    zip_level: publish_zip.Level = .deflate,
    /// Where fetched runtimes are kept; null is the per-user cache
    /// (`runtimes.cacheDir`).
    runtime_cache: ?[]const u8 = null,
    /// How a missing runtime is downloaded; null is the network
    /// (`update.HttpFetcher`) when `fetch_runtimes` is on.
    runtime_fetcher: ?update.Fetcher = null,
    /// Download a missing pinned runtime while publishing. Off: only cached
    /// runtimes are used.
    fetch_runtimes: bool = true,
    /// Where ISCC / hdiutil / appimagetool are looked for; null reads the
    /// process environment. A test hands in an empty one, so no real install
    /// is ever run by accident.
    tools_env: ?platform_tools.Env = null,
    /// Run a platform tool that is found (false writes the scripts only).
    run_platform_tools: bool = true,
    /// The web game module the Web target ships; null finds it the way
    /// `zigame build --web` does (`web.findModule`): `ZIGAME_WEB_WASM` — read
    /// only when `env` is null, so a test's machine reads no process
    /// environment — then beside the running zigame.
    web_module: ?[]const u8 = null,
    /// Where Connect itch.io downloads butler from; null is broth over the
    /// network (`update.HttpFetcher`) when `fetch_butler` is on. A test's fake
    /// broth (`gate14/fixture.FakeBroth`).
    broth: ?update.Fetcher = null,
    /// Download butler when Connect asks and `broth` is null. Off: the
    /// install says so and downloads nothing (a test that forgot its fake).
    fetch_butler: bool = true,
    /// Who signed a downloaded butler's executables (Windows); null asks
    /// Windows itself (`authenticode.zig`). A test's fake Windows.
    authenticode: ?butler_install.Verifier = null,
    /// Which butler build Connect installs; null is this machine's.
    butler_channel: ?butler_install.Channel = null,
    /// The archive a checksum-checked install must be; null is the engine's
    /// pin (`butler_install.pinFor`).
    butler_pin: ?butler_install.Pin = null,
};

/// **Why the last publish's signing failed**, in the signing tool's own words
/// (`Session.publish_failure`): `error.SigningFailed` carries none, and the
/// `/publish` sheet says it under the Build button. Fixed storage on the
/// Session — no allocation, nothing to free; emptied by every publish.
pub const Failure = struct {
    buffer: [max_failure_bytes]u8 = undefined,
    len: usize = 0,

    /// The words ("" when the last publish did not fail to sign).
    pub fn text(self: *const Failure) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Failure, words: []const u8) void {
        // Cut on a character, never inside one: the sheet draws these bytes.
        self.len = if (words.len <= self.buffer.len) words.len else wholeCharacters(words, self.buffer.len);
        @memcpy(self.buffer[0..self.len], words[0..self.len]);
    }

    fn clear(self: *Failure) void {
        self.len = 0;
    }
};

/// Most bytes of a signing failure `Failure` keeps (the tool's output, its
/// exit code and the command it ran; longer is cut).
pub const max_failure_bytes = 2048;

/// How many of `bytes[0..length]` end on a whole UTF-8 character: `length`,
/// or less when it would cut a character in two (dvui's decoder refuses a
/// broken sequence — a text drawn from cut bytes once panicked the sheet).
pub fn wholeCharacters(bytes: []const u8, length: usize) usize {
    var start = @min(length, bytes.len);
    const end = start;
    while (start > 0 and bytes[start - 1] & 0xC0 == 0x80) start -= 1;
    if (start == 0) return 0;
    const lead = start - 1;
    const needed = std.unicode.utf8ByteSequenceLength(bytes[lead]) catch return lead;
    return if (lead + needed <= end) end else lead;
}

// ─── The vtable doors ────────────────────────────────────────────────────────

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

pub fn opGetSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    return getSettings(sessionOf(ctx), allocator);
}
pub fn opSetSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    return setSettings(sessionOf(ctx), json);
}
pub fn opPlan(ctx: *anyopaque, allocator: Allocator, request: api.PublishRequest) api.PublishError!api.PublishPlan {
    return plan(sessionOf(ctx), allocator, request);
}
pub fn opPublish(ctx: *anyopaque, allocator: Allocator, request: api.PublishRequest) api.PublishError!api.PublishReport {
    return publish(sessionOf(ctx), allocator, request);
}
pub fn opUpload(ctx: *anyopaque, allocator: Allocator, request: api.UploadRequest) api.PublishError!api.UploadReport {
    return upload(sessionOf(ctx), allocator, request);
}
pub fn opConnect(ctx: *anyopaque, allocator: Allocator, request: api.ConnectRequest) api.PublishError!api.ConnectReport {
    return connect(sessionOf(ctx), allocator, request);
}

/// Log the detail of a refusal and answer its error (one-error set, so it
/// coerces to whichever error union the caller returns).
fn fail(comptime what: []const u8, detail: anytype, comptime mapped: anytype) @TypeOf(mapped) {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

// ─── Settings ────────────────────────────────────────────────────────────────

/// `project.json` as it is on disk now (an agent's file tools may have edited
/// it since the session read it). Free with `deinit`.
fn readManifest(session: *Session, allocator: Allocator) api.Error!std.json.Parsed(manifest_mod.Manifest) {
    const bytes = session.project.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes) catch return error.IoFailed;
    defer allocator.free(bytes);
    return manifest_mod.parse(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("publish: project.json", @errorName(err), error.InvalidField),
    };
}

pub fn getSettings(session: *Session, allocator: Allocator) api.Error![]u8 {
    var parsed = try readManifest(session, allocator);
    defer parsed.deinit();
    const settings = parsed.value.publish orelse publish_settings.Settings{};
    return settings.json(allocator);
}

pub fn setSettings(session: *Session, json: []const u8) api.Error!void {
    const allocator = session.allocator;
    const patch = publish_settings.manifestPatch(allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_publish_settings", "expected targets, itch, channels and/or update_url", error.InvalidField),
    };
    defer allocator.free(patch);
    const candidate = session.project.manifestWithPatch(allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer allocator.free(candidate);
    const parsed = manifest_mod.parse(allocator, candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_publish_settings", "a target, the itch.io page (user/game), a channel or the https:// update URL is not valid", error.InvalidField),
    };
    parsed.deinit();
    session.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
}

// ─── What a publish reads ────────────────────────────────────────────────────

/// One release tag (`v<version>`).
const Release = struct {
    version: []const u8,
    commit: []const u8,
};

/// Everything a plan and a publish decide from, read once. Strings live in
/// `scratch`.
const Facts = struct {
    name: []const u8,
    current: []const u8,
    icon: []const u8,
    settings: publish_settings.Settings,
    releases: []const Release,
    /// The newest release by version ("" before the first).
    last: []const u8,
    /// The history, when the project is a git repository of its own.
    has_git: bool,
    /// The checkpoints since the newest release reachable from HEAD.
    changelog: []const []const u8,
};

fn gather(session: *Session, scratch: Allocator) api.PublishError!Facts {
    var parsed = try readManifest(session, scratch);
    // Everything below is copied into `scratch`, so the parse can go.
    defer parsed.deinit();
    const manifest = &parsed.value;
    const metadata = manifest.metadataSettings() catch return error.InvalidField;

    var name_buffer: [name_mod.max_len]u8 = undefined;
    const name = name_mod.sanitize(&name_buffer, manifest.name);
    var settings = manifest.publish orelse publish_settings.Settings{};
    settings = .{
        .targets = if (settings.targets) |list| try scratch.dupe(Target, list) else null,
        .itch = try scratch.dupe(u8, settings.itch),
        .channels = try copyChannels(scratch, settings.channels),
        .update_url = try scratch.dupe(u8, settings.update_url),
    };

    var facts = Facts{
        .name = try scratch.dupe(u8, name),
        .current = try scratch.dupe(u8, metadata.version),
        .icon = try scratch.dupe(u8, metadata.icon),
        .settings = settings,
        .releases = &.{},
        .last = "",
        .has_git = false,
        .changelog = &.{},
    };

    var history = history_mod.History.open(scratch, session.io, session.project.root) catch |err| {
        log.info("publish: no release history ({s}); no checkpoint, tag or changelog", .{@errorName(err)});
        return facts;
    };
    defer history.deinit();
    facts.has_git = true;
    facts.releases = try listReleases(&history, scratch);
    for (facts.releases) |release| {
        if (facts.last.len == 0 or update.isNewer(release.version, facts.last)) facts.last = release.version;
    }
    facts.changelog = try changelogSince(&history, scratch, facts.releases);
    return facts;
}

fn copyChannels(scratch: Allocator, channels: ?std.json.ArrayHashMap([]const u8)) error{OutOfMemory}!?std.json.ArrayHashMap([]const u8) {
    const table = channels orelse return null;
    var copy: std.json.ArrayHashMap([]const u8) = .{};
    var entries = table.map.iterator();
    while (entries.next()) |entry| {
        try copy.map.put(scratch, try scratch.dupe(u8, entry.key_ptr.*), try scratch.dupe(u8, entry.value_ptr.*));
    }
    return copy;
}

/// Every release tag (`v<version>`) with the commit it names. Listed from all
/// of `refs/tags/` and kept by shape, so `/history`'s `v/<slug>` and a
/// person's own `vacation` tag are never mistaken for one.
fn listReleases(history: *history_mod.History, scratch: Allocator) api.PublishError![]const Release {
    const raw = history.runner.output(scratch, &.{
        "for-each-ref",
        "--format=%(refname:strip=2)%1f%(*objectname)%1f%(objectname)",
        "refs/tags/",
    }) catch return error.GitFailed;
    var list: std.ArrayList(Release) = .empty;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, 0x1f);
        const ref = fields.next() orelse continue;
        const peeled = fields.next() orelse "";
        const object = fields.next() orelse "";
        const version = releaseVersionOf(ref) orelse continue;
        try list.append(scratch, .{
            .version = version,
            // An annotated tag names its commit through `*objectname`; a
            // lightweight one someone made by hand IS the commit.
            .commit = if (peeled.len > 0) peeled else object,
        });
    }
    return list.toOwnedSlice(scratch);
}

/// The version a tag name releases (`v1.0.1` → `1.0.1`), or null for any
/// other tag.
pub fn releaseVersionOf(tag: []const u8) ?[]const u8 {
    if (tag.len < 2 or !std.mem.startsWith(u8, tag, release_tag_prefix)) return null;
    const version = tag[release_tag_prefix.len..];
    if (!std.ascii.isDigit(version[0])) return null;
    if (!@import("../project/metadata_settings.zig").validVersion(version)) return null;
    return version;
}

/// The checkpoints since the nearest release commit HEAD descends from, as
/// the changelog's captions (`publish_changelog.captions`).
fn changelogSince(history: *history_mod.History, scratch: Allocator, releases: []const Release) api.PublishError![]const []const u8 {
    const listed = history.list(scratch, .{ .limit = max_history, .main_line = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.GitFailed,
    };
    // `listed` owns its own arena; the captions are copied out of it.
    defer listed.deinit();
    var entries: std.ArrayList(publish_changelog.Entry) = .empty;
    defer entries.deinit(scratch);
    walk: for (listed.checkpoints) |checkpoint| {
        for (releases) |release| {
            if (std.mem.eql(u8, release.commit, checkpoint.id)) break :walk;
        }
        try entries.append(scratch, .{
            .id = checkpoint.id,
            .subject = checkpoint.subject,
            .newer_than_current = checkpoint.newer_than_current,
            .rollback_of = checkpoint.rollback_of,
        });
    }
    const captions = try publish_changelog.captions(scratch, entries.items);
    for (captions) |*caption| caption.* = try scratch.dupe(u8, caption.*);
    return captions;
}

/// The version a request publishes. Written into `scratch`.
fn versionFor(scratch: Allocator, request: api.PublishRequest, current: []const u8) error{OutOfMemory}![]const u8 {
    if (request.version) |explicit| return scratch.dupe(u8, std.mem.trim(u8, explicit, " \t"));
    var buffer: [publish_version.max_len]u8 = undefined;
    return scratch.dupe(u8, publish_version.bump(&buffer, current, request.bump));
}

/// Why publishing `version` would be refused (null when it would not), for
/// the plan's list and the publish's error alike.
const Refusal = struct { err: api.PublishError, message: []const u8 };

fn versionRefusal(scratch: Allocator, facts: *const Facts, version: []const u8) error{OutOfMemory}!?Refusal {
    if (version.len == 0 or !@import("../project/metadata_settings.zig").validVersion(version)) {
        return .{ .err = error.InvalidField, .message = try std.fmt.allocPrint(scratch, "\"{s}\" is not a version (dotted numbers, like 1.0.1)", .{version}) };
    }
    for (facts.releases) |release| {
        if (std.mem.eql(u8, release.version, version)) {
            return .{ .err = error.AlreadyReleased, .message = try std.fmt.allocPrint(scratch, "{s} is already released; bump the version", .{version}) };
        }
    }
    if (facts.last.len > 0 and !update.isNewer(version, facts.last)) {
        return .{ .err = error.VersionNotNewer, .message = try std.fmt.allocPrint(scratch, "{s} is not newer than the last release, {s}: installed copies would never update to it", .{ version, facts.last }) };
    }
    return null;
}

/// The platform a publish target runs on (`windows` and `installer` share
/// Windows' launcher); null for `web`, which ships the web game module
/// instead of a launcher (`resolveWebModule`).
fn runtimeTarget(target: Target) ?runtimes.Target {
    return switch (target) {
        .windows, .installer => .windows_x86_64,
        .linux => .linux_x86_64,
        .macos => .macos_aarch64,
        .web => null,
    };
}

/// Where a target's launcher comes from, in the words a person reads.
const Launcher = struct {
    /// The launcher to ship; null when there is none yet (see `reason` and
    /// `note`).
    path: ?[]const u8 = null,
    /// Why the target cannot be built here ("" when it can).
    reason: []const u8 = "",
    /// What building it does first ("" when nothing): a download.
    note: []const u8 = "",
    /// It is the running executable (its build mode is this binary's own).
    from_self: bool = false,
    /// It is this machine's own platform: no cross-build rules apply.
    host: bool = false,
    /// The Web target of a project with its own Zig: the engine archive it is
    /// linked with (beside the module, or the pinned one); null otherwise.
    archive: ?[]const u8 = null,
};

/// `look` never downloads (the plan); `fetch` downloads a pinned runtime
/// that is not cached (the publish).
const Resolve = enum { look, fetch };

/// The launcher `target` ships on this machine: a handed-in one, this
/// machine's own executable, or the runtime this engine pins for that
/// platform — cached, or downloaded and verified when `how` is `fetch`.
/// A project with its own Zig (`src/root.zig`) builds no target until the
/// person trusts it (`Session.trusted`): every build of
/// it compiles that code, the desktop's library and the browser's link alike.
fn resolveLauncher(session: *Session, scratch: Allocator, target: Target, how: Resolve) error{OutOfMemory}!Launcher {
    const host = session.publish_host;
    if (!session.trusted and native_compiler.hasSource(session.io, session.project.root)) {
        return .{ .reason = bundle.untrusted_native_sentence };
    }
    const wanted = runtimeTarget(target) orelse return webLauncher(session, scratch, how);
    const is_host = runtimes.Target.host() == wanted;
    for (host.runtimes) |runtime| {
        if (runtimeTarget(runtime.target) == wanted) return .{ .path = runtime.path, .host = is_host };
    }
    if (is_host) {
        if (host.launcher) |path| return .{ .path = path, .host = true };
        if (host.own_executable) |path| return .{ .path = path, .from_self = true, .host = true };
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = std.process.executablePath(session.io, &buffer) catch return .{ .reason = "this system does not let zigame find its own executable", .host = true };
        return .{ .path = try scratch.dupe(u8, buffer[0..length]), .from_self = true, .host = true };
    }

    var manifest = (if (session.runtime_manifest_override) |json| runtimes.parse(scratch, json) else runtimes.pinned(scratch)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .reason = "this engine's runtime pin cannot be read" },
    };
    defer manifest.deinit();
    const system = osWord(target.os());
    const entry = manifest.entry(wanted) orelse return .{
        .reason = try std.fmt.allocPrint(scratch, "no {s} runtime is published for this engine yet (D26): build it on {s}, or with Publish from GitHub", .{ system, system }),
    };
    const cache = host.runtime_cache orelse (runtimes.cacheDir(scratch) orelse return .{ .reason = "this machine names no per-user folder to keep runtimes in" });
    var size_buffer: [32]u8 = undefined;
    const size = bundle.humanSize(&size_buffer, entry.size);
    switch (how) {
        .look => return switch (runtimes.status(session.io, scratch, &manifest, wanted, cache, runtimes.Target.host())) {
            .cached => .{ .path = try runtimes.cachedPath(scratch, cache, wanted, entry) },
            .missing => if (host.fetch_runtimes or host.runtime_fetcher != null)
                .{ .note = try std.fmt.allocPrint(scratch, "downloads the pinned {s} runtime first ({s}, sha256-checked)", .{ system, size }) }
            else
                .{ .reason = try std.fmt.allocPrint(scratch, "the pinned {s} runtime is not downloaded (`zigame runtimes fetch {f}`)", .{ system, shell_word.of(wanted.key()) }) },
            .host, .not_pinned => .{ .reason = try std.fmt.allocPrint(scratch, "no {s} runtime is published for this engine yet (D26)", .{system}) },
        },
        .fetch => {
            var http = update.HttpFetcher{ .allocator = scratch, .io = session.io, .budget_ms = runtimes.download_budget_ms };
            const fetcher: ?update.Fetcher = host.runtime_fetcher orelse (if (host.fetch_runtimes) http.fetcher() else null);
            const resolved = runtimes.ensure(.{
                .allocator = scratch,
                .io = session.io,
                .manifest = &manifest,
                .target = wanted,
                .cache_dir = cache,
                .fetcher = fetcher,
                .host = runtimes.Target.host(),
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .reason = try std.fmt.allocPrint(scratch, "the {s} runtime could not be used: {s}", .{ system, runtimes.describe(err) }) },
            };
            if (resolved.source == .downloaded) log.info("publish: downloaded the {s} runtime ({s})", .{ system, size });
            return .{ .path = resolved.path };
        },
    }
}

/// The Web target's module, and for a project with its own Zig (D30 (9),
/// docs/WEB.md -> "Native code") what linking that needs: the engine archive
/// beside the module (`zig build web` makes both), else the one this engine
/// pins, cached or downloaded like the module (trust is settled in
/// `resolveLauncher`, as for every target). The compiler is looked for when it
/// builds.
fn webLauncher(session: *Session, scratch: Allocator, how: Resolve) error{OutOfMemory}!Launcher {
    var launcher = try resolveWebModule(session, scratch, how);
    if (!native_compiler.hasSource(session.io, session.project.root)) return launcher;
    if (launcher.reason.len > 0) return launcher;
    if (launcher.path) |module| {
        if (try web.findArchive(scratch, session.io, module)) |beside| {
            launcher.archive = beside;
            return launcher;
        }
    }
    const beside = if (launcher.path) |module| try web.archivePath(scratch, module) else "beside the module";
    const pinned = try pinnedWebFile(session, scratch, how, .archive, beside);
    if (pinned.reason.len > 0) return .{ .reason = pinned.reason };
    launcher.archive = pinned.path;
    if (pinned.note.len > 0) {
        launcher.note = if (launcher.note.len > 0) try std.fmt.allocPrint(scratch, "{s}; {s}", .{ launcher.note, pinned.note }) else pinned.note;
    }
    return launcher;
}

/// The Web target's module: the web game module, or why there is none. (A
/// 3D-physics game builds too: the module has Jolt, D28.)
fn resolveWebModule(session: *Session, scratch: Allocator, how: Resolve) error{OutOfMemory}!Launcher {
    const host = session.publish_host;
    if (host.web_module) |path| {
        const stat = Dir.cwd().statFile(session.io, path, .{}) catch return .{
            .reason = try std.fmt.allocPrint(scratch, "the web game module {s} is not there: build it with `zig build web`", .{path}),
        };
        if (stat.kind != .file) return .{ .reason = try std.fmt.allocPrint(scratch, "{s} is not a file: build the web game module with `zig build web`", .{path}) };
        return .{ .path = path };
    }
    var owned_env: ?butler.ProcessEnv = null;
    defer if (owned_env) |*env| env.deinit();
    const named: ?[]const u8 = if (host.env == null) blk: {
        owned_env = butler.ProcessEnv.init(scratch) catch null;
        break :blk if (owned_env) |*env| env.map.get(web.module_env) else null;
    } else null;
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const exe: ?[]const u8 = if (std.process.executablePath(session.io, &buffer)) |length| buffer[0..length] else |_| null;
    const found = web.findModule(scratch, session.io, .{ .env = named, .exe_path = exe }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .reason = try std.fmt.allocPrint(scratch, "{s} names no file: build the web game module with `zig build web`", .{web.module_env}) },
    };
    if (found) |path| return .{ .path = path };
    return pinnedWebFile(session, scratch, how, .module, "");
}

/// The browser module, or the engine archive, this engine pins (a downloaded
/// editor has neither beside it): cached, or downloaded and checked like a
/// runtime when `how` is `fetch`. `beside` is where the archive was looked
/// for first (unused for the module).
fn pinnedWebFile(session: *Session, scratch: Allocator, how: Resolve, file: runtimes.WebFile, beside: []const u8) error{OutOfMemory}!Launcher {
    const host = session.publish_host;
    const noun = file.noun();
    const none: Launcher = .{ .reason = switch (file) {
        .module => "no web game module (zigame.wasm) beside this zigame: build it with `zig build web`, or name it with ZIGAME_WEB_WASM",
        .archive => try web.unpinnedArchive(scratch, beside),
    } };
    var manifest = (if (session.runtime_manifest_override) |json| runtimes.parse(scratch, json) else runtimes.pinned(scratch)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return none,
    };
    defer manifest.deinit();
    const entry = manifest.webFile(file) orelse return none;
    const cache = host.runtime_cache orelse (runtimes.cacheDir(scratch) orelse return .{ .reason = try std.fmt.allocPrint(scratch, "this machine names no per-user folder to keep the {s} in", .{noun}) });
    var size_buffer: [32]u8 = undefined;
    const size = bundle.humanSize(&size_buffer, entry.size);
    switch (how) {
        .look => return switch (runtimes.webFileStatus(session.io, scratch, &manifest, cache, file)) {
            .cached => .{ .path = try runtimes.cachedWebFilePath(scratch, cache, file, entry) },
            else => if (host.fetch_runtimes or host.runtime_fetcher != null)
                .{ .note = try std.fmt.allocPrint(scratch, "downloads the pinned {s} first ({s}, sha256-checked)", .{ noun, size }) }
            else
                .{ .reason = try std.fmt.allocPrint(scratch, "the pinned {s} is not downloaded (`zigame build --web` downloads it)", .{noun}) },
        },
        .fetch => {
            var http = update.HttpFetcher{ .allocator = scratch, .io = session.io, .budget_ms = runtimes.download_budget_ms };
            const fetcher: ?update.Fetcher = host.runtime_fetcher orelse (if (host.fetch_runtimes) http.fetcher() else null);
            const resolved = runtimes.ensureWebFile(.{
                .allocator = scratch,
                .io = session.io,
                .manifest = &manifest,
                .cache_dir = cache,
                .fetcher = fetcher,
            }, file) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .reason = try std.fmt.allocPrint(scratch, "the {s} could not be used: {s}", .{ noun, runtimes.describe(err) }) },
            };
            if (resolved.source == .downloaded) log.info("publish: downloaded the {s} ({s})", .{ noun, size });
            return .{ .path = resolved.path };
        },
    }
}

/// The build mode as `zig build -Doptimize=` spells it. Not `@tagName`: on the
/// pinned Zig the tags are `debug`/`safe`/`fast`/`small` (`std.lang.Optimize`),
/// which is not what a person reading "ReleaseFast" in the docs looks for.
pub fn modeName(mode: std.builtin.OptimizeMode) []const u8 {
    return switch (mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

fn osWord(os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        .windows => "Windows",
        .linux => "Linux",
        .macos => "macOS",
        else => @tagName(os),
    };
}

fn environment(session: *Session, owned: *?butler.ProcessEnv, allocator: Allocator) butler.Env {
    if (session.publish_host.env) |env| return env;
    owned.* = butler.ProcessEnv.init(allocator) catch return .{};
    return owned.*.?.env();
}

const ButlerStatus = struct {
    state: api.ButlerState,
    path: []const u8,
    message: []const u8,
};

/// What the plan says when no butler is found (the sheet offers Connect).
pub const not_installed_message = "butler, itch.io's uploader, is not installed: Connect itch.io installs it from itch.io, checked, into zigame's own tools folder (not PATH).";
/// …and when it is found but not logged in.
pub const not_logged_in_message = "butler is not logged in: Connect itch.io runs `butler login`, which opens itch.io in your browser.";

fn butlerStatus(session: *Session, scratch: Allocator, env: butler.Env, explicit: ?[]const u8, itch: []const u8) error{OutOfMemory}!ButlerStatus {
    const path = (try butler.find(scratch, session.io, env, explicit)) orelse return .{
        .state = .not_installed,
        .path = "",
        .message = not_installed_message,
    };
    if (!try butler.loggedIn(scratch, session.io, env)) return .{
        .state = .not_logged_in,
        .path = path,
        .message = not_logged_in_message,
    };
    if (itch.len == 0) return .{
        .state = .no_itch_target,
        .path = path,
        .message = "No itch.io page is set: type yours as user/game.",
    };
    return .{ .state = .ready, .path = path, .message = "" };
}

fn releaseFolder(session: *Session, scratch: Allocator, version: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(scratch, &.{ session.project.root, "dist", "releases", version });
}

fn newArena(allocator: Allocator) error{OutOfMemory}!*std.heap.ArenaAllocator {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(allocator);
    return arena;
}

fn destroyArena(arena: *std.heap.ArenaAllocator) void {
    const child = arena.child_allocator;
    arena.deinit();
    child.destroy(arena);
}

/// The errors `check` finds in the files, as the build would (`bundle.build`
/// refuses on the same list).
fn checkErrors(session: *Session, allocator: Allocator) api.Error!usize {
    const diagnostics = try validate_mod.validateProject(allocator, &session.project, &session.registry);
    defer validate_mod.freeDiagnostics(allocator, diagnostics);
    var errors: usize = 0;
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            errors += 1;
            log.err("publish: {s}: {s}", .{ diagnostic.path orelse "project", diagnostic.message });
        }
    }
    return errors;
}

// ─── plan_publish ────────────────────────────────────────────────────────────

pub fn plan(session: *Session, allocator: Allocator, request: api.PublishRequest) api.PublishError!api.PublishPlan {
    const arena = try newArena(allocator);
    errdefer destroyArena(arena);
    const scratch = arena.allocator();
    const facts = try gather(session, scratch);

    const version = try versionFor(scratch, request, facts.current);
    const next = publish_version.Next.of(facts.current);
    var problems: std.ArrayList([]const u8) = .empty;
    if (try versionRefusal(scratch, &facts, version)) |refusal| try problems.append(scratch, refusal.message);
    if (session.play_state != .stopped) try problems.append(scratch, "The game is playing: stop it first.");
    const errors = try checkErrors(session, scratch);
    if (errors > 0) try problems.append(scratch, try std.fmt.allocPrint(scratch, "check finds {d} error{s}: run /check and fix {s} first.", .{ errors, if (errors == 1) "" else "s", if (errors == 1) "it" else "them" }));
    const has_key = hasKey(session, scratch);
    if (facts.settings.update_url.len > 0 and !has_key) try problems.append(scratch, try std.fmt.allocPrint(scratch, "An update URL is set but the project has no update key. {s}.", .{try history_keys_check.howToGetAKey(scratch, session.project.root, ".")}));
    if (try signingProblem(session, scratch)) |problem| try problems.append(scratch, problem);

    var buffer: [publish_settings.max_targets]Target = undefined;
    const targets = facts.settings.targetList(&buffer);
    const planned = try scratch.alloc(api.PublishTargetPlan, targets.len);
    var buildable: usize = 0;
    for (targets, planned) |target, *row| {
        row.* = try targetPlan(session, scratch, &facts.settings, target);
        if (row.reason.len == 0) buildable += 1;
    }
    if (buildable == 0) try problems.append(scratch, "No target can be built on this machine.");
    var others: std.ArrayList(api.PublishTargetPlan) = .empty;
    for (publish_settings.all_targets) |target| {
        if (facts.settings.builds(target)) continue;
        try others.append(scratch, try targetPlan(session, scratch, &facts.settings, target));
    }

    var icon_problem: []const u8 = "";
    if (facts.icon.len > 0) {
        if (icon_mod.load(scratch, &session.project, facts.icon)) |image| {
            var loaded = image;
            loaded.deinit(scratch);
        } else |err| icon_problem = try std.fmt.allocPrint(scratch, "the icon cannot be used: {s}", .{icon_mod.describe(err)});
    }

    var owned_env: ?butler.ProcessEnv = null;
    defer if (owned_env) |*env| env.deinit();
    const status = try butlerStatus(session, scratch, environment(session, &owned_env, scratch), null, facts.settings.itch);

    const released_path = try std.fs.path.join(scratch, &.{ try releaseFolder(session, scratch, facts.current), release_file });
    const released = if (Dir.cwd().access(session.io, released_path, .{})) |_| true else |_| false;
    // Preselect: publish what is there if it is new and unreleased, else a patch.
    const suggested: api.PublishBump = blk: {
        if (released or std.mem.eql(u8, facts.current, @import("../project/metadata_settings.zig").default_version)) break :blk .patch;
        if (try versionRefusal(scratch, &facts, facts.current) != null) break :blk .patch;
        break :blk .none;
    };

    return .{
        .arena = arena,
        .name = facts.name,
        .current_version = facts.current,
        .last_release = facts.last,
        .version = version,
        .next_patch = try scratch.dupe(u8, next.patch()),
        .next_minor = try scratch.dupe(u8, next.minor()),
        .next_major = try scratch.dupe(u8, next.major()),
        .suggested_bump = suggested,
        .changelog = facts.changelog,
        .targets = planned,
        .others = try others.toOwnedSlice(scratch),
        .icon = facts.icon,
        .icon_problem = icon_problem,
        .update_url = facts.settings.update_url,
        .has_update_key = has_key,
        .itch = facts.settings.itch,
        .butler = status.state,
        .butler_path = status.path,
        .butler_message = status.message,
        .problems = try problems.toOwnedSlice(scratch),
        .folder = try releaseFolder(session, scratch, version),
        .released = released,
    };
}

fn targetPlan(session: *Session, scratch: Allocator, settings: *const publish_settings.Settings, target: Target) error{OutOfMemory}!api.PublishTargetPlan {
    const launcher = try resolveLauncher(session, scratch, target, .look);
    return .{
        .target = target,
        .launcher = launcher.path orelse "",
        .reason = launcher.reason,
        .note = launcher.note,
        .channel = try scratch.dupe(u8, settings.channel(target)),
    };
}

fn hasKey(session: *Session, scratch: Allocator) bool {
    const key = sign.loadSecret(scratch, session.io, session.project.root) catch return false;
    return key != null;
}

// ─── publish ─────────────────────────────────────────────────────────────────

pub fn publish(session: *Session, allocator: Allocator, request: api.PublishRequest) api.PublishError!api.PublishReport {
    session.publish_failure.clear();
    if (session.play_state != .stopped) return fail("publish", "the game is playing; press Stop first", error.PlayInProgress);
    const arena = try newArena(allocator);
    errdefer destroyArena(arena);
    const scratch = arena.allocator();
    const facts = try gather(session, scratch);
    const version = try versionFor(scratch, request, facts.current);

    // 1. Everything that refuses, before anything is written.
    if (try versionRefusal(scratch, &facts, version)) |refusal| {
        log.err("publish: {s}", .{refusal.message});
        return refusal.err;
    }
    const errors = try checkErrors(session, scratch);
    if (errors > 0) return fail("publish", "check finds errors; nothing was built", error.ProjectInvalid);
    if (facts.settings.update_url.len > 0 and !hasKey(session, scratch)) {
        return fail("publish", try std.fmt.allocPrint(scratch, "an update URL is set but .zigame/update-key.secret is missing. {s}", .{try history_keys_check.howToGetAKey(scratch, session.project.root, ".")}), error.NoSigningKey);
    }
    // The person's signing setup: one that is there and cannot be used
    // refuses now, before anything is written — no build could honour it.
    // This signer signs the platform artefacts (the `.app`, the setup exe);
    // `bundle.build` reads the same setup for the executables it makes.
    var signer = try signing.Signer.init(session.allocator, session.io, session.signingSetup(), session.project.root);
    defer signer.deinit();
    if (signer.failure) |words| return signingFailed(session, words);
    var buffer: [publish_settings.max_targets]Target = undefined;
    const targets = facts.settings.targetList(&buffer);
    var skipped: std.ArrayList(api.PublishSkip) = .empty;
    var groups: [3]?Group = .{ null, null, null };
    // The Web target builds from the web game module, beside the platform groups.
    var web_module: ?[]const u8 = null;
    var web_archive: ?[]const u8 = null;
    for (targets) |target| {
        const launcher = try resolveLauncher(session, scratch, target, .fetch);
        const path = launcher.path orelse {
            try skipped.append(scratch, .{ .target = target, .reason = launcher.reason });
            continue;
        };
        const platform = runtimeTarget(target) orelse {
            web_module = path;
            web_archive = launcher.archive;
            continue;
        };
        const slot = &groups[@backingInt(platform)];
        if (slot.* == null) slot.* = .{ .platform = platform, .launcher = path, .from_self = launcher.from_self, .host = launcher.host };
        slot.*.?.add(target);
    }
    var any = web_module != null;
    for (groups) |group| {
        if (group != null) any = true;
    }
    if (!any) return fail("publish", "no target can be built on this machine", error.NothingToBuild);

    var warnings: std.ArrayList([]const u8) = .empty;
    if (!facts.has_git) try warnings.append(scratch, "The project is not a git repository: no release checkpoint, no release tag, and an empty changelog.");

    // 2. The version, the changelog, the ignore line.
    if (!std.mem.eql(u8, version, facts.current)) {
        const patch = try std.fmt.allocPrint(scratch, "{{\"version\":{f}}}", .{std.json.fmt(version, .{})});
        try session.ops().setMetadataSettings(patch);
    }
    const section = try publish_changelog.section(scratch, version, facts.changelog);
    const existing = session.project.readFile(scratch, publish_changelog.file_name, 1 << 22) catch "";
    const merged = try publish_changelog.prepend(scratch, existing, version, section);
    session.project.writeFile(publish_changelog.file_name, merged) catch return fail("publish", "CHANGELOG.md could not be written", error.IoFailed);
    try ensureIgnored(session, scratch, &warnings);

    // 3. ONE checkpoint.
    var checkpoint: []const u8 = "";
    if (facts.has_git) {
        const caption = try std.fmt.allocPrint(scratch, "{s}{s}", .{ publish_changelog.release_prefix, version });
        const made = try session.ops().checkpoint(scratch, .{ .summary = caption, .kind = .direct_edit });
        checkpoint = made.commit;
    }

    // 4. The builds.
    const folder = try releaseFolder(session, scratch, version);
    Dir.cwd().deleteTree(session.io, folder) catch {};
    Dir.cwd().createDirPath(session.io, folder) catch return fail("publish", folder, error.IoFailed);
    const notes = try publish_changelog.notes(scratch, facts.changelog);
    var artefacts: std.ArrayList(api.PublishArtefact) = .empty;
    var launcher_shipped: []const u8 = "";
    var launcher_mode: []const u8 = "";
    for (&groups) |*slot| {
        const group = if (slot.*) |*present| present else continue;
        buildGroup(session, scratch, .{
            .group = group,
            .folder = folder,
            .name = facts.name,
            .version = version,
            .settings = &facts.settings,
            .notes = notes,
            .signer = &signer,
        }, &artefacts, &warnings) catch |err| {
            // D15/D27: a build whose signing failed publishes nothing — not
            // even the half of the release built before it (a signed
            // latest.json included). The checkpoint stays, so the same
            // version builds again once signing works.
            if (err == error.SigningFailed) Dir.cwd().deleteTree(session.io, folder) catch {};
            return err;
        };
        if (group.host or launcher_shipped.len == 0) {
            launcher_shipped = group.launcher;
            launcher_mode = if (group.from_self) modeName(builtin.mode) else "supplied";
        }
    }
    if (web_module) |module| {
        try buildWeb(session, scratch, .{ .folder = folder, .name = facts.name, .version = version, .module = module, .archive = web_archive }, &artefacts);
        if (launcher_shipped.len == 0) {
            launcher_shipped = module;
            launcher_mode = "web module";
        }
    }
    if (std.mem.eql(u8, launcher_mode, modeName(.debug))) try warnings.append(scratch, "This zigame is a Debug build, so the game ships a Debug launcher (larger and slower). Publish from a ReleaseFast zigame for players.");
    try warnUnsigned(scratch, artefacts.items, &warnings);
    const carried: carried_files.Rule = .of(&session.project);
    for (try private_files.leftBehind(scratch, session.io, session.project.root, carried)) |found| {
        try warnings.append(scratch, try std.fmt.allocPrint(scratch, "{s}: {f}.", .{ found.file, found }));
    }
    const notable = try private_files.notable(scratch, session.io, session.project.root, carried);
    if (notable.left_out) |found| try warnings.append(scratch, try std.fmt.allocPrint(scratch, "{s}: {f}.", .{ found.paths[0], found }));
    for (notable.along) |found| try warnings.append(scratch, try std.fmt.allocPrint(scratch, "{s}: {f}.", .{ found.path, found }));

    const changelog_path = try std.fs.path.join(scratch, &.{ folder, publish_changelog.file_name });
    Dir.cwd().writeFile(session.io, .{ .sub_path = changelog_path, .data = section }) catch return fail("publish", changelog_path, error.IoFailed);
    try artefacts.append(scratch, try fileArtefact(session, scratch, .changelog, null, changelog_path, false));

    // 5. The tag.
    var tag: []const u8 = "";
    if (facts.has_git) {
        tag = try std.fmt.allocPrint(scratch, "{s}{s}", .{ release_tag_prefix, version });
        try makeTag(session, scratch, tag, version, notes, checkpoint);
        session.noteHistoryChanged();
    }

    var report = api.PublishReport{
        .arena = arena,
        .name = facts.name,
        .version = version,
        .previous_version = facts.last,
        .tag = tag,
        .checkpoint = checkpoint,
        .folder = folder,
        .changelog = facts.changelog,
        .launcher = launcher_shipped,
        .launcher_mode = launcher_mode,
        .artefacts = try artefacts.toOwnedSlice(scratch),
        .skipped = try skipped.toOwnedSlice(scratch),
        .warnings = try warnings.toOwnedSlice(scratch),
    };
    try writeReleaseFile(session, scratch, &report);
    log.info("released {s} {s}: {d} artefacts in {s}", .{ facts.name, version, report.artefacts.len, folder });
    return report;
}

/// The targets one platform's launcher builds, sharing one folder bundle
/// (`windows` and `installer` both come from the Windows bundle).
const Group = struct {
    platform: runtimes.Target,
    launcher: []const u8,
    /// The launcher is the running executable.
    from_self: bool,
    /// The platform is this machine's own.
    host: bool,
    wants: [publish_settings.max_targets]bool = @splat(false),

    fn add(self: *Group, target: Target) void {
        self.wants[@backingInt(target)] = true;
    }

    fn has(self: *const Group, target: Target) bool {
        return self.wants[@backingInt(target)];
    }
};

const BuildOptions = struct {
    group: *const Group,
    folder: []const u8,
    name: []const u8,
    version: []const u8,
    settings: *const publish_settings.Settings,
    notes: []const u8,
    /// Signs the platform artefacts with the person's setup.
    signer: *signing.Signer,
};

/// One platform's bundle and everything made from it, in
/// `dist/releases/<v>/<platform key>/` (`bundle.build` puts another platform's
/// bundle under its key itself), plus its share zip beside them.
fn buildGroup(session: *Session, scratch: Allocator, options: BuildOptions, artefacts: *std.ArrayList(api.PublishArtefact), warnings: *std.ArrayList([]const u8)) api.PublishError!void {
    const group = options.group;
    const io = session.io;
    const platform = group.platform;
    const system = osWord(osOf(platform));
    const out_dir = if (group.host) try std.fs.path.join(scratch, &.{ options.folder, platform.key() }) else options.folder;
    const single = group.has(.windows);
    // The updater replaces what a player downloaded: the single file on
    // Windows, the folder (from its tarball) on Linux. A `.app` is not
    // updated, and an update is published where its platform builds it.
    const wants_update = options.settings.update_url.len > 0 and (single or group.has(.linux));
    const updates = wants_update and group.host;
    if (wants_update and !group.host) {
        try warnings.append(scratch, try std.fmt.allocPrint(scratch, "The {s} build carries no updater: an update is published where its platform builds it ({s}, or Publish from GitHub).", .{ system, system }));
    }
    var report = bundle.Report{};
    defer report.deinit(scratch);
    var built = bundle.build(.{
        .allocator = scratch,
        .io = io,
        .project_dir = session.project.root,
        .out_dir = out_dir,
        .executable = group.launcher,
        .target = platform,
        .customize_windows_executable = session.publish_host.customize_windows_executable,
        .single_file = single,
        .update_url = if (updates) options.settings.update_url else null,
        .update_notes = options.notes,
        .update_target_key = platform.key(),
        // The person's own setup: the folder's launcher and the single
        // file are signed after the payload is appended and before the update
        // is published, exactly as `zigame build` signs them.
        .signing = session.signingSetup(),
        // The project's own Zig is built for the bundle only for a project the
        // person trusts; the plan said so already.
        .native = if (session.trusted) .build else .untrusted,
    }, &report) catch |err| {
        if (err == error.SigningFailed) return signingFailed(session, report.signing_failure orelse "the signing tool failed and said nothing");
        for (report.diagnostics) |diagnostic| {
            if (diagnostic.severity == .err) log.err("publish: {s}: {s}", .{ diagnostic.path orelse "project", diagnostic.message });
        }
        if (err == error.SignatureDamaged) log.err("publish: {s}", .{pe_signature.describe(error.SignatureDamaged)});
        if (err == error.NameOfGameDir) log.err("publish: {s}; give the project another name", .{bundle.name_of_game_dir_words});
        log.err("publish: the {s} build failed ({s})", .{ platform.key(), @errorName(err) });
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ProjectInvalid => error.ProjectInvalid,
            error.NoSigningKey => error.NoSigningKey,
            else => error.IoFailed,
        };
    };
    defer built.deinit();
    const beside = std.fs.path.dirname(built.root) orelse return error.IoFailed;

    const bundle_target: ?Target = if (group.has(.windows)) .windows else if (group.has(.linux)) .linux else if (group.has(.macos)) .macos else .installer;
    // What signing said of the folder's launcher and of the single file: the
    // zip carries the first, the update whichever it is a copy of.
    const launcher_path = try std.fs.path.join(scratch, &.{ built.root, built.executable_name });
    const folder_signed = try signedOf(scratch, built.signing.entries.items, launcher_path);
    const single_signed = if (built.single_file) |file| try signedOf(scratch, built.signing.entries.items, file.path) else Signed{};
    try artefacts.append(scratch, folder_signed.apply(.{ .kind = .folder, .target = bundle_target, .path = try scratch.dupe(u8, built.root), .size = built.total_bytes }));
    if (built.single_file) |file| {
        try artefacts.append(scratch, single_signed.apply(try fileArtefact(session, scratch, .single_file, .windows, file.path, true)));
    }
    if (built.update) |published| {
        try artefacts.append(scratch, try fileArtefact(session, scratch, .update_manifest, bundle_target, published.manifest_path, false));
        const update_signed = if (built.single_file != null) single_signed else folder_signed;
        try artefacts.append(scratch, update_signed.apply(.{
            .kind = .update_artefact,
            .target = bundle_target,
            .path = try scratch.dupe(u8, published.artefact_path),
            .size = published.size,
            .sha256 = try scratch.dupe(u8, &published.sha256),
        }));
    }

    // The share zip: the folder bundle, under its own name.
    const zip_name = try std.fmt.allocPrint(scratch, "{s}-{s}-{s}.zip", .{ built.name, options.version, platform.key() });
    for (zip_name) |*byte| {
        if (byte.* == ' ') byte.* = '_';
    }
    const zip_path = try std.fs.path.join(scratch, &.{ options.folder, zip_name });
    _ = publish_zip.write(scratch, io, built.root, zip_path, .{
        .prefix = built.name,
        .executable_name = built.executable_name,
        .level = session.publish_host.zip_level,
    }) catch |err| {
        log.err("publish: the share zip failed ({s})", .{@errorName(err)});
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.IoFailed,
        };
    };
    try artefacts.append(scratch, folder_signed.apply(try fileArtefact(session, scratch, .share_zip, bundle_target, zip_path, false)));

    var tools = Tools.init(session, scratch);
    defer tools.deinit();
    if (group.has(.installer)) {
        var setup = inno.write(scratch, io, built.root, beside, .{ .name = built.name }) catch |err| {
            log.err("publish: the installer script failed ({s})", .{@errorName(err)});
            return error.IoFailed;
        };
        defer setup.deinit();
        try artefacts.append(scratch, try fileArtefact(session, scratch, .installer_script, .installer, setup.script_path, false));
        if (try tools.find(.iscc, warnings)) |iscc| {
            var run = platform_tools.buildInstaller(scratch, io, iscc, setup.script_path, beside, built.name) catch |err| return toolFailed(err);
            defer run.deinit();
            if (run.artefact) |made| {
                // Signed once ISCC has made it, and measured after.
                const setup_signed = try signArtefact(session, scratch, options.signer, made, .windows, built.name);
                try artefacts.append(scratch, setup_signed.apply(try fileArtefact(session, scratch, .installer, .installer, made, true)));
            } else try warnings.append(scratch, try std.fmt.allocPrint(scratch, "ISCC failed (exit {?d}): {s}", .{ run.exit_code, run.output }));
        }
    }
    if (group.has(.linux)) {
        var tarball = linux_package.write(scratch, io, built.root, beside, .{ .name = built.name, .target = platform }) catch |err| {
            log.err("publish: the Linux tarball failed ({s})", .{@errorName(err)});
            return error.IoFailed;
        };
        defer tarball.deinit();
        try artefacts.append(scratch, try fileArtefact(session, scratch, .tarball, .linux, tarball.archive_path, true));
        if (try tools.find(.appimagetool, warnings)) |appimagetool| {
            var run = platform_tools.buildAppImage(scratch, io, appimagetool, built.root, beside, .{
                .name = built.name,
                .version = options.version,
                .arch = platform.arch(),
                .slug = tarball.slug,
                .launcher = built.executable_name,
                .archive = std.fs.path.basename(tarball.archive_path),
            }) catch |err| return toolFailed(err);
            defer run.deinit();
            if (run.artefact) |made| {
                try artefacts.append(scratch, try fileArtefact(session, scratch, .appimage, .linux, made, false));
            } else try warnings.append(scratch, try std.fmt.allocPrint(scratch, "appimagetool failed (exit {?d}): {s}", .{ run.exit_code, run.output }));
        }
    }
    if (group.has(.macos)) {
        var app = mac_app.write(scratch, io, built.root, beside, .{ .name = built.name, .target = platform }) catch |err| {
            log.err("publish: the .app failed ({s})", .{@errorName(err)});
            return error.IoFailed;
        };
        defer app.deinit();
        // Signed BEFORE hdiutil packs it: a .dmg of an unsigned .app ships
        // unsigned (D26 x D27, as `platform_tools.buildArtefacts` does).
        const app_signed = try signArtefact(session, scratch, options.signer, app.path, .mac_app, built.name);
        var dmg: ?api.PublishArtefact = null;
        if (try tools.find(.hdiutil, warnings)) |hdiutil| {
            var run = platform_tools.buildDmg(scratch, io, hdiutil, app.path, beside, built.name, options.version) catch |err| return toolFailed(err);
            defer run.deinit();
            if (run.artefact) |made| {
                dmg = app_signed.apply(try fileArtefact(session, scratch, .dmg, .macos, made, true));
            } else try warnings.append(scratch, try std.fmt.allocPrint(scratch, "hdiutil failed (exit {?d}): {s}", .{ run.exit_code, run.output }));
        }
        // What itch.io gets: the .dmg when there is one, else the .app.
        try artefacts.append(scratch, app_signed.apply(.{ .kind = .app, .target = .macos, .path = try scratch.dupe(u8, app.path), .size = app.bytes, .uploads = dmg == null }));
        if (dmg) |made| try artefacts.append(scratch, made);
    }
}

const WebBuild = struct {
    folder: []const u8,
    name: []const u8,
    version: []const u8,
    module: []const u8,
    /// The engine archive a native project is linked with (`webLauncher`).
    archive: ?[]const u8 = null,
};

/// The Web target: the browser folder under `<release>/web/` and its zip
/// beside the other zips, `<Name>-<version>-web.zip` — the file
/// `upload_release` pushes to the target's channel (`html5` by default).
fn buildWeb(session: *Session, scratch: Allocator, options: WebBuild, artefacts: *std.ArrayList(api.PublishArtefact)) api.PublishError!void {
    const out_dir = try std.fs.path.join(scratch, &.{ options.folder, "web" });
    const zip_name = try std.fmt.allocPrint(scratch, "{s}-{s}{s}", .{ options.name, options.version, web.zip_suffix });
    const zip_path = try std.fs.path.join(scratch, &.{ options.folder, zip_name });
    var report = bundle.Report{};
    defer report.deinit(scratch);
    var built = web.build(.{
        .allocator = scratch,
        .io = session.io,
        .project_dir = session.project.root,
        .out_dir = out_dir,
        .name = options.name,
        .module_path = options.module,
        .archive_path = options.archive,
        .zip_path = zip_path,
        // The project's own Zig is linked only for a project the person
        // trusts, as a Session builds it (D30 (9)); the plan said so already.
        .native = if (session.trusted) .build else .untrusted,
    }, &report) catch |err| {
        for (report.diagnostics) |diagnostic| {
            if (diagnostic.severity == .err) log.err("publish: {s}: {s}", .{ diagnostic.path orelse "project", diagnostic.message });
        }
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ProjectInvalid => fail("publish", "check finds errors, or the project's native code did not link; the web build was refused", error.ProjectInvalid),
            // The plan answered these already; only a file changed since can bring them back.
            error.NotAWebModule, error.ModuleNotFound => fail("publish", "the web build was refused (the reason is in the log)", error.NothingToBuild),
            else => fail("publish", "the web build failed", error.IoFailed),
        };
    };
    defer built.deinit();
    try artefacts.append(scratch, .{ .kind = .folder, .target = .web, .path = try scratch.dupe(u8, built.root), .size = built.total_bytes });
    try artefacts.append(scratch, try fileArtefact(session, scratch, .web_zip, .web, zip_path, true));
}

fn osOf(platform: runtimes.Target) std.Target.Os.Tag {
    return switch (platform.os()) {
        .windows => .windows,
        .linux => .linux,
        .macos => .macos,
    };
}

fn toolFailed(err: anyerror) api.PublishError {
    log.err("publish: a platform tool could not run ({s})", .{@errorName(err)});
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IoFailed,
    };
}

/// The platform tools as a publish finds them: the host's environment (or the
/// test's), each missing one said once, in the words `platform_tools` has.
const Tools = struct {
    scratch: Allocator,
    io: std.Io,
    env: platform_tools.Env,
    owned: ?platform_tools.ProcessEnv = null,
    run: bool,

    fn init(session: *Session, scratch: Allocator) Tools {
        var tools = Tools{ .scratch = scratch, .io = session.io, .env = .{}, .run = session.publish_host.run_platform_tools };
        if (session.publish_host.tools_env) |env| {
            tools.env = env;
        } else if (platform_tools.processEnv(scratch)) |process| {
            tools.owned = process;
            tools.env = process.env;
        } else |_| {}
        return tools;
    }

    fn deinit(self: *Tools) void {
        if (self.owned) |*process| process.deinit();
    }

    /// The tool's path when it is here and tools are to run; otherwise its
    /// hint joins the warnings.
    fn find(self: *Tools, tool: platform_tools.Tool, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!?[]const u8 {
        if (!self.run) return null;
        const found = try platform_tools.find(self.scratch, self.io, tool, self.env);
        if (found == null) try warnings.append(self.scratch, tool.hint());
        return found;
    }
};

// ─── Signing ───────────────────────────────────────────────────────────

/// Stop a publish because signing failed (D15/D27): nothing is published. The
/// tool's words go to the log line by line and to `Session.publish_failure`,
/// which the `/publish` sheet shows.
fn signingFailed(session: *Session, words: []const u8) api.PublishError {
    session.publish_failure.set(words);
    log.err("publish: signing failed, so the build stops here and nothing is published:", .{});
    var lines = std.mem.splitScalar(u8, words, '\n');
    while (lines.next()) |line| log.err("publish:   {s}", .{std.mem.trimEnd(u8, line, "\r")});
    return error.SigningFailed;
}

/// Why the person's signing setup would refuse a publish (a file that is
/// there and cannot be used), or null. For the plan's problems.
fn signingProblem(session: *Session, scratch: Allocator) error{OutOfMemory}!?[]const u8 {
    var signer = try signing.Signer.init(session.allocator, session.io, session.signingSetup(), session.project.root);
    defer signer.deinit();
    const words = signer.failure orelse return null;
    const problem = try std.fmt.allocPrint(scratch, "{s}. Fix it with `zigame signing set` before publishing.", .{words});
    if (problem.len > 0) problem[0] = std.ascii.toUpper(problem[0]);
    return problem;
}

/// What signing said of one executable, in the report's words.
const Signed = struct {
    outcome: ?api.PublishSigned = null,
    note: []const u8 = "",

    /// `artefact`, saying so.
    fn apply(self: Signed, artefact: api.PublishArtefact) api.PublishArtefact {
        var said = artefact;
        said.signing = self.outcome;
        said.signing_note = self.note;
        return said;
    }
};

/// The line signing wrote for `path`, copied into `scratch`; nothing when it
/// wrote none (not a PE, or signing does not apply).
fn signedOf(scratch: Allocator, entries: []const signing.Entry, path: []const u8) error{OutOfMemory}!Signed {
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.path, path)) continue;
        return .{
            .outcome = switch (entry.outcome) {
                .signed => .signed,
                .notarized => .notarized,
                .unsigned => .unsigned,
            },
            .note = try scratch.dupe(u8, entry.note),
        };
    }
    return .{};
}

/// How a platform artefact is signed.
const SignAs = enum { windows, mac_app };

/// Sign one platform artefact with the person's setup: a Windows executable
/// (the setup exe ISCC made) or a macOS `.app`. A failure stops the publish.
fn signArtefact(session: *Session, scratch: Allocator, signer: *signing.Signer, path: []const u8, how: SignAs, display_name: []const u8) api.PublishError!Signed {
    const before = signer.report.entries.items.len;
    const outcome = switch (how) {
        .windows => signer.signWindows(path, display_name),
        .mac_app => signer.signMacApp(path),
    };
    outcome catch |err| switch (err) {
        error.SigningFailed => return signingFailed(session, signer.failure orelse "the signing tool failed and said nothing"),
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("publish: signing", @errorName(err), error.IoFailed),
    };
    return signedOf(scratch, signer.report.entries.items[before..], path);
}

/// One warning per distinct reason an artefact is NOT signed ("SmartScreen
/// warns players..."): the folder's launcher and the single file share theirs,
/// so a release that signs nothing says it once.
fn warnUnsigned(scratch: Allocator, artefacts: []const api.PublishArtefact, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var said: std.ArrayList([]const u8) = .empty;
    for (artefacts) |artefact| {
        if (artefact.signing != .unsigned) continue;
        const seen = for (said.items) |note| {
            if (std.mem.eql(u8, note, artefact.signing_note)) break true;
        } else false;
        if (seen) continue;
        try said.append(scratch, artefact.signing_note);
        const warning = try std.fmt.allocPrint(scratch, "{s}.", .{artefact.signing_note});
        if (warning.len > 0) warning[0] = std.ascii.toUpper(warning[0]);
        try warnings.append(scratch, warning);
    }
}

fn fileArtefact(session: *Session, scratch: Allocator, kind: api.PublishArtefactKind, target: ?Target, path: []const u8, uploads: bool) api.PublishError!api.PublishArtefact {
    const stat = Dir.cwd().statFile(session.io, path, .{}) catch return fail("publish", path, error.IoFailed);
    const digest = update.hashFile(scratch, session.io, path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("publish", path, error.IoFailed),
    };
    return .{
        .kind = kind,
        .target = target,
        .path = try scratch.dupe(u8, path),
        .size = stat.size,
        .sha256 = try scratch.dupe(u8, &digest),
        .uploads = uploads,
    };
}

/// `.gitignore` gains `dist/` (once), so a release — 50 MB of executables —
/// never lands in a checkpoint; anything under `dist/` git already tracks is
/// untracked (the files stay on disk).
fn ensureIgnored(session: *Session, scratch: Allocator, warnings: *std.ArrayList([]const u8)) api.PublishError!void {
    const existing = session.project.readFile(scratch, ".gitignore", 1 << 20) catch "";
    var lines = std.mem.splitScalar(u8, existing, '\n');
    var ignored = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "dist/") or std.mem.eql(u8, line, "/dist/") or std.mem.eql(u8, line, "dist") or std.mem.eql(u8, line, "/dist")) ignored = true;
    }
    if (!ignored) {
        const separator: []const u8 = if (existing.len == 0 or existing[existing.len - 1] == '\n') "" else "\n";
        const updated = try std.fmt.allocPrint(scratch, "{s}{s}\n# zigame releases (dist/releases/<version>): built from the project, never committed\n{s}\n", .{ existing, separator, gitignore_line });
        session.project.writeFile(".gitignore", updated) catch return fail("publish", ".gitignore could not be written", error.IoFailed);
    }
    var history = history_mod.History.open(scratch, session.io, session.project.root) catch return;
    defer history.deinit();
    const tracked = history.runner.output(scratch, &.{ "ls-files", "--", "dist" }) catch return;
    if (tracked.len == 0) return;
    if (!(history.runner.succeeds(scratch, &.{ "rm", "-r", "-q", "--cached", "--", "dist" }) catch false)) return error.GitFailed;
    try warnings.append(scratch, "dist/ was tracked by git; it is untracked now (the files stay on disk).");
}

fn makeTag(session: *Session, scratch: Allocator, tag: []const u8, version: []const u8, notes: []const u8, checkpoint: []const u8) api.PublishError!void {
    var history = history_mod.History.open(scratch, session.io, session.project.root) catch return error.GitFailed;
    defer history.deinit();
    const message = try std.fmt.allocPrint(scratch, "{s}{s}\n\n{s}\n", .{ publish_changelog.release_prefix, version, notes });
    const target: []const u8 = if (checkpoint.len > 0) checkpoint else "HEAD";
    // From a file, never `-m`: the notes are every caption since the last
    // release, and past Windows' 32,767-character command line the tag failed
    // after the checkpoint and every build — the same way on every retry.
    // `.zigame/` is git-ignored and the project's own.
    const message_relative = ".zigame/release-tag-message.txt";
    const message_path = try std.fs.path.join(scratch, &.{ session.project.root, message_relative });
    if (std.fs.path.dirname(message_path)) |parent| std.Io.Dir.cwd().createDirPath(session.io, parent) catch {};
    std.Io.Dir.cwd().writeFile(session.io, .{ .sub_path = message_path, .data = message }) catch |err|
        return fail("publish: the tag message could not be written", @errorName(err), error.GitFailed);
    defer std.Io.Dir.cwd().deleteFile(session.io, message_path) catch {};
    const ok = history.runner.succeeds(scratch, &.{ "tag", "-a", tag, "-F", message_relative, target }) catch false;
    if (!ok) return fail("publish", "git could not tag the release", error.GitFailed);
}

/// `release.json`: the artefacts with paths relative to the release folder,
/// so the folder can be moved and still uploaded.
const ReleaseFile = struct {
    zigame_release: u32 = 1,
    name: []const u8,
    version: []const u8,
    tag: []const u8,
    previous_version: []const u8,
    changelog: []const []const u8,
    artefacts: []const Entry,

    const Entry = struct {
        kind: []const u8,
        target: ?[]const u8,
        path: []const u8,
        size: u64,
        sha256: []const u8,
        uploads: bool,
        /// `signed` / `notarized` / `unsigned`, or null where signing does
        /// not apply. Absent from a release made before signing was.
        signing: ?[]const u8 = null,
        signing_note: []const u8 = "",
    };
};

fn writeReleaseFile(session: *Session, scratch: Allocator, report: *const api.PublishReport) api.PublishError!void {
    const entries = try scratch.alloc(ReleaseFile.Entry, report.artefacts.len);
    for (report.artefacts, entries) |artefact, *entry| {
        entry.* = .{
            .kind = @tagName(artefact.kind),
            .target = if (artefact.target) |target| target.text() else null,
            .path = try relativeSlashes(scratch, report.folder, artefact.path),
            .size = artefact.size,
            .sha256 = artefact.sha256,
            .uploads = artefact.uploads,
            .signing = if (artefact.signing) |signed| @tagName(signed) else null,
            .signing_note = artefact.signing_note,
        };
    }
    const document = ReleaseFile{
        .name = report.name,
        .version = report.version,
        .tag = report.tag,
        .previous_version = report.previous_version,
        .changelog = report.changelog,
        .artefacts = entries,
    };
    var out: std.Io.Writer.Allocating = .init(scratch);
    std.json.Stringify.value(document, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    const path = try std.fs.path.join(scratch, &.{ report.folder, release_file });
    Dir.cwd().writeFile(session.io, .{ .sub_path = path, .data = out.written() }) catch return fail("publish", path, error.IoFailed);
}

/// `full` relative to `base`, `/`-separated.
fn relativeSlashes(scratch: Allocator, base: []const u8, full: []const u8) error{OutOfMemory}![]const u8 {
    var relative = full;
    if (full.len > base.len and std.mem.startsWith(u8, full, base)) relative = std.mem.trimStart(u8, full[base.len..], "/\\");
    const copy = try scratch.dupe(u8, relative);
    for (copy) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return copy;
}

// ─── upload_release ──────────────────────────────────────────────────────────

/// `upload_release`, to the end: every push, one after another, waited for.
/// The CLI's door; the `/publish` sheet steps the same `UploadJob` once a
/// frame instead, so it can draw each push's progress.
pub fn upload(session: *Session, allocator: Allocator, request: api.UploadRequest) api.PublishError!api.UploadReport {
    const job = try UploadJob.start(session, allocator, request);
    while (!(job.step() catch |err| {
        job.cancel();
        return err;
    })) job.pause();
    return job.finish();
}

/// **An upload in progress**: the pushes `upload_release` makes, each butler
/// started in the background (`publish_butler.Running`) so its owner can draw
/// progress between them. `start` makes every refusal the op makes, and
/// touches the `Session` only there: `step` reads nothing of it, so it runs
/// from the sheet's frame with the Session doing other work.
/// Whether `path` (an artefact as `release.json` names it) stays inside its
/// release folder: relative, no `..`, no drive or UNC prefix, no part that
/// starts with `-` (butler's options), not empty.
pub fn uploadablePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    if (path.len >= 2 and path[1] == ':') return false;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var any = false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
        if (part[0] == '-') return false;
        any = true;
    }
    return any and path[0] != '/' and path[0] != '\\';
}

pub const UploadJob = struct {
    allocator: Allocator,
    /// Owns everything the finished report holds.
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    version: []const u8,
    itch: []const u8,
    planned: []const Planned,
    pushes: std.ArrayList(api.UploadPush) = .empty,
    next: usize = 0,
    running: ?*butler.Running = null,

    const Planned = struct {
        target: Target,
        channel: []const u8,
        file: []const u8,
        argv: []const []const u8,
    };

    /// Where an upload is, for a progress line.
    pub const Progress = struct {
        /// The push under way (0 first), or `count` once all are done.
        index: usize,
        count: usize,
        channel: []const u8,
        /// That push's `progress` (0..1), once butler reported one.
        fraction: ?f32,
    };

    /// Check what the op checks — in the order the sheet explains it: a
    /// release, butler, a login, a page — and plan one push per uploadable
    /// artefact. Starts nothing yet.
    pub fn start(session: *Session, allocator: Allocator, request: api.UploadRequest) api.PublishError!*UploadJob {
        const arena = try newArena(allocator);
        errdefer destroyArena(arena);
        const scratch = arena.allocator();
        var parsed = try readManifest(session, scratch);
        defer parsed.deinit();
        const settings = parsed.value.publish orelse publish_settings.Settings{};
        const metadata = parsed.value.metadataSettings() catch return error.InvalidField;
        const version = try scratch.dupe(u8, request.version orelse metadata.version);
        if (!@import("../project/metadata_settings.zig").validVersion(version)) {
            return fail("upload_release", "the version is not MAJOR.MINOR.PATCH", error.InvalidField);
        }

        const folder = try releaseFolder(session, scratch, version);
        const release_path = try std.fs.path.join(scratch, &.{ folder, release_file });
        const release_bytes = Dir.cwd().readFileAlloc(session.io, release_path, scratch, .limited(1 << 20)) catch {
            return fail("upload_release", "no release of that version is built (publish first)", error.NoRelease);
        };
        const release = std.json.parseFromSliceLeaky(ReleaseFile, scratch, release_bytes, .{ .ignore_unknown_fields = true }) catch {
            return fail("upload_release", "release.json is not readable", error.NoRelease);
        };
        var owned_env: ?butler.ProcessEnv = null;
        defer if (owned_env) |*env| env.deinit();
        const env = environment(session, &owned_env, scratch);
        const butler_path = (try butler.find(scratch, session.io, env, request.butler)) orelse {
            return fail("upload_release", "butler is not installed", error.ButlerMissing);
        };
        if (!try butler.loggedIn(scratch, session.io, env)) return fail("upload_release", "butler is not logged in (butler login)", error.NotLoggedIn);
        if (settings.itch.len == 0) return fail("upload_release", "no itch.io page is set (publish.itch)", error.NoItchTarget);
        const itch = try scratch.dupe(u8, settings.itch);

        var planned: std.ArrayList(Planned) = .empty;
        for (release.artefacts) |entry| {
            if (!entry.uploads) continue;
            const target = Target.parse(entry.target orelse continue) orelse continue;
            const channel = try scratch.dupe(u8, settings.channel(target));
            // `release.json` spells paths with `/`; the file system may not.
            // It is a file in the project, so a stranger's (or a pre-approved
            // edit's): an artefact names a file INSIDE the release folder,
            // never `../../.ssh`, an absolute path, a leading `-` butler would
            // read as an option, or anything through a link
            // (2026-11-18).
            if (!uploadablePath(entry.path)) {
                return fail("upload_release", "release.json names an artefact outside its release folder", error.InvalidField);
            }
            const native = try scratch.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
            const file = try std.fs.path.join(scratch, &.{ folder, native });
            if (!@import("../project/project.zig").writableUnder(session.io, folder, file)) {
                return fail("upload_release", "an artefact of release.json goes through a link", error.InvalidField);
            }
            try planned.append(scratch, .{
                .target = target,
                .channel = channel,
                .file = file,
                .argv = try butler.pushArgv(scratch, butler_path, file, itch, channel, version),
            });
        }
        if (planned.items.len == 0) return fail("upload_release", "the release has nothing to upload", error.NoRelease);
        const self = try allocator.create(UploadJob);
        self.* = .{
            .allocator = allocator,
            .arena = arena,
            .io = session.io,
            .version = version,
            .itch = itch,
            .planned = try planned.toOwnedSlice(scratch),
        };
        return self;
    }

    /// Move on without waiting: collect a push that finished, start the next.
    /// True once every push has finished.
    pub fn step(self: *UploadJob) error{OutOfMemory}!bool {
        const scratch = self.arena.allocator();
        if (self.running) |running| {
            if (running.poll().status == .running) return false;
            const pushed = try running.pushed(scratch);
            running.destroy();
            self.running = null;
            const plan_row = self.planned[self.next];
            try self.pushes.append(scratch, .{
                .target = plan_row.target,
                .channel = plan_row.channel,
                .file = plan_row.file,
                .argv = plan_row.argv,
                .ok = pushed.ok,
                .exit_code = pushed.exit_code,
                .output = pushed.output,
                .build_id = pushed.build_id,
            });
            if (pushed.build_id) |build| log.info("upload: {s}:{s} is build {d}", .{ self.itch, plan_row.channel, build });
            self.next += 1;
        }
        if (self.next >= self.planned.len) return true;
        const plan_row = self.planned[self.next];
        log.info("upload: butler push {s} {s}:{s} --userversion {s}", .{ plan_row.file, self.itch, plan_row.channel, self.version });
        self.running = try butler.Running.start(self.allocator, plan_row.argv);
        return false;
    }

    /// A short wait between `step`s for a caller that blocks (the CLI).
    pub fn pause(self: *UploadJob) void {
        std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch {};
    }

    /// Where the upload is.
    pub fn progress(self: *UploadJob) Progress {
        if (self.next >= self.planned.len) return .{ .index = self.planned.len, .count = self.planned.len, .channel = "", .fraction = 1 };
        const fraction = if (self.running) |running| running.poll().progress else null;
        return .{ .index = self.next, .count = self.planned.len, .channel = self.planned[self.next].channel, .fraction = fraction };
    }

    /// The report, once `step` said true. Consumes the job.
    pub fn finish(self: *UploadJob) api.UploadReport {
        const report = api.UploadReport{ .arena = self.arena, .version = self.version, .itch = self.itch, .pushes = self.pushes.items };
        self.allocator.destroy(self);
        return report;
    }

    /// Stop a push under way (butler is killed) and free the job.
    pub fn cancel(self: *UploadJob) void {
        if (self.running) |running| running.destroy();
        destroyArena(self.arena);
        self.allocator.destroy(self);
    }
};

// ─── connect_itch ────────────────────────────────────────────────────────────

/// **Connect itch.io's install**: butler from broth, checked, into the
/// engine's per-user tools folder (`package/butler_install.zig`). The network
/// and the signature check come from `Session.publish_host` (a test's fakes).
/// `installed.path` is the caller's to free.
pub fn installButler(session: *Session, allocator: Allocator) error{OutOfMemory}!butler_install.Outcome {
    var owned_env: ?butler.ProcessEnv = null;
    defer if (owned_env) |*env| env.deinit();
    const env = environment(session, &owned_env, allocator);
    const tools = env.tools_dir orelse return .{ .refused = butler_install.Words.of("this machine names no per-user folder to keep butler in (no LOCALAPPDATA / XDG_DATA_HOME / home)", .{}) };
    const host = session.publish_host;
    var http = update.HttpFetcher{ .allocator = allocator, .io = session.io, .budget_ms = butler_install.download_budget_ms, .user_agent = "zigame-connect/1" };
    const fetcher = host.broth orelse (if (host.fetch_butler) http.fetcher() else return .{ .refused = butler_install.Words.of("downloading butler is switched off here: install it from {s}", .{butler_install.install_url}) });
    return butler_install.install(.{
        .allocator = allocator,
        .io = session.io,
        .fetcher = fetcher,
        .tools_dir = tools,
        .channel = host.butler_channel,
        .verifier = host.authenticode,
        .pin = host.butler_pin,
    });
}

/// **`butler login`, watched**: started in the background with its output
/// read (the link it prints) while the owner polls for the key it writes.
pub const LoginWatch = struct {
    allocator: Allocator,
    io: std.Io,
    running: *butler.Running,
    /// Where the key will appear (`--identity`).
    credentials: []u8,

    /// Where a login is.
    pub const State = enum {
        /// butler waits for the browser.
        waiting,
        /// The key is there: butler can push.
        logged_in,
        /// butler ended without a key (it failed, or was refused a terminal).
        ended,
    };

    pub fn poll(self: *LoginWatch) State {
        if (butler.hasKey(self.io, self.credentials)) return .logged_in;
        return if (self.running.poll().status == .running) .waiting else .ended;
    }

    /// The link butler printed ("" until it has), copied into `out`.
    pub fn link(self: *LoginWatch, out: []u8) []const u8 {
        return self.running.linkText(out);
    }

    /// butler's own words when it ended without a key.
    pub fn words(self: *LoginWatch, out: []u8) []const u8 {
        const failure = self.running.failureText(out);
        if (failure.len > 0) return failure;
        return self.running.tail(out);
    }

    /// Stop butler if it still waits, and free the watch.
    pub fn destroy(self: *LoginWatch) void {
        self.running.destroy();
        self.allocator.free(self.credentials);
        self.allocator.destroy(self);
    }
};

/// What starting a login did.
pub const LoginStart = union(enum) {
    started: *LoginWatch,
    /// Already logged in: nothing was started.
    logged_in,
    refused: butler_install.Words,
};

/// Start `butler login --identity <credentials>` in the background (the
/// sheet's Connect), unless butler is logged in already.
pub fn startLogin(session: *Session, allocator: Allocator) error{OutOfMemory}!LoginStart {
    var owned_env: ?butler.ProcessEnv = null;
    defer if (owned_env) |*env| env.deinit();
    const env = environment(session, &owned_env, allocator);
    if (try butler.loggedIn(allocator, session.io, env)) return .logged_in;
    const butler_path = (try butler.find(allocator, session.io, env, null)) orelse return .{ .refused = butler_install.Words.of("butler is not installed", .{}) };
    defer allocator.free(butler_path);
    const credentials = (try butler.credentialsPath(allocator, env)) orelse return .{ .refused = butler_install.Words.of("this machine names no home folder for butler's login", .{}) };
    errdefer allocator.free(credentials);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const argv = try butler.loginArgv(arena_state.allocator(), butler_path, credentials);
    log.info("connect: {s} login --identity {s}", .{ butler_path, credentials });
    const running = try butler.Running.start(allocator, argv);
    errdefer running.destroy();
    const watch = try allocator.create(LoginWatch);
    watch.* = .{ .allocator = allocator, .io = session.io, .running = running, .credentials = credentials };
    return .{ .started = watch };
}

/// How long `connect` waits for a login it reads the output of.
pub const login_wait_ms: u64 = 10 * 60 * 1000;

/// `connect_itch`, to the end (the CLI's door): install butler when none is
/// found, then — unless it is logged in — run its login and wait for it to
/// end, which it does once it has written the key.
pub fn connect(session: *Session, allocator: Allocator, request: api.ConnectRequest) api.PublishError!api.ConnectReport {
    const arena = try newArena(allocator);
    errdefer destroyArena(arena);
    const scratch = arena.allocator();
    var report = api.ConnectReport{ .arena = arena, .butler_path = "", .installed = false, .version = "", .proof = "", .logged_in = false, .login_link = "", .problem = "" };

    var owned_env: ?butler.ProcessEnv = null;
    defer if (owned_env) |*env| env.deinit();
    const env = environment(session, &owned_env, scratch);
    var butler_path = try butler.find(scratch, session.io, env, request.butler);
    if (butler_path == null) {
        switch (try installButler(session, scratch)) {
            .installed => |installed| {
                butler_path = installed.path;
                report.installed = true;
                report.version = try scratch.dupe(u8, installed.version());
                report.proof = try scratch.dupe(u8, installed.proof.message());
            },
            .refused => |words| {
                log.err("connect_itch: {s}", .{words.message()});
                report.problem = try scratch.dupe(u8, words.message());
                return report;
            },
        }
    }
    report.butler_path = butler_path.?;
    report.logged_in = try butler.loggedIn(scratch, session.io, env);
    if (report.logged_in or !request.login) return report;

    const credentials = (try butler.credentialsPath(scratch, env)) orelse {
        report.problem = "this machine names no home folder for butler's login";
        return report;
    };
    const argv = try butler.loginArgv(scratch, report.butler_path, credentials);
    if (request.terminal) {
        // butler talks to the person: its link, its browser, its terminal.
        const program_path = @import("../util/program_path.zig");
        var environ = program_path.childEnviron(scratch) catch null;
        defer if (environ) |*map| map.deinit();
        var child = child_run.start(session.io, .{
            .argv = argv,
            .environ_map = if (environ) |*map| map else null,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch |err| {
            report.problem = try std.fmt.allocPrint(scratch, "butler could not be started ({s})", .{@errorName(err)});
            return report;
        };
        _ = child.wait(session.io) catch {};
    } else {
        const running = try butler.Running.start(allocator, argv);
        defer running.destroy();
        // Wait for butler to end, not for the key: it writes the key, then
        // ends, and only once it has ended is all it printed read, the link
        // among it. A key seen first can leave the link in the pipe.
        var waited: u64 = 0;
        while (waited < login_wait_ms and running.poll().status == .running) : (waited += 10) {
            std.Io.sleep(session.io, .fromMilliseconds(10), .awake) catch break;
        }
        var link_buffer: [butler.max_link_bytes]u8 = undefined;
        report.login_link = try scratch.dupe(u8, running.linkText(&link_buffer));
        if (!butler.hasKey(session.io, credentials)) {
            var words_buffer: [butler.max_line_len]u8 = undefined;
            const failure = running.failureText(&words_buffer);
            report.problem = try std.fmt.allocPrint(scratch, "butler login ended without logging in{s}{s}", .{ if (failure.len > 0) ": " else "", failure });
        }
    }
    report.logged_in = try butler.loggedIn(scratch, session.io, env);
    if (!report.logged_in and report.problem.len == 0) report.problem = "butler login ended without logging in";
    return report;
}

test {
    _ = @import("publish_ops_tests.zig");
    _ = @import("connect_ops_tests.zig");
    _ = @import("../package/publish_tests.zig");
    _ = @import("../package/butler_install.zig");
    _ = @import("../package/authenticode.zig");
    _ = @import("../project/publish_settings.zig");
}
