//! **zigame updates itself** (docs/PACKAGING.md → "zigame updates itself").
//!
//! The editor's own update, built on the games' updater (`update.zig`): the
//! same signed manifest format, the same `update.check` (the signature is
//! verified before anything in the list is believed), the same streamed,
//! size-capped, hashed download. What differs is what gets replaced: not a
//! game's bundle but the copy of zigame a person installed, one of `Kind`.
//!
//! - **The list** is `zigame-update.json`, attached to every release beside
//!   `runtimes.json`. It names the download for each kind of install with its
//!   size and SHA-256, and is signed with the key whose public half is built
//!   in (`update_release_key.zig`). A build with no key never updates itself.
//!   It is not `runtimes.json`: that file is the pin embedded in the binary,
//!   so it cannot name the downloads the binary ships in.
//! - **Staging** (`stage`) downloads the one file this install needs into
//!   `<work>/staged/<version>/`, checks its size and digest against the
//!   verified list, unpacks it, checks the program inside (its format, and on
//!   macOS the app's signature with `codesign` and Gatekeeper's `spctl`) and
//!   writes `<work>/pending.json`. Anything short of that deletes what it wrote:
//!   the installed copy is never touched while it runs.
//! - **The swap** (`update_engine_swap.zig`) happens only when no editor of
//!   this install is open: at an editor's start, or right after the editor
//!   closed for **Update and restart**. It keeps the version it replaces, so
//!   **Go back** needs no network.
//!
//! Every path here is absolute and comes from where the running program is,
//! never from the downloaded list.
const std = @import("std");
const builtin = @import("builtin");
const update = @import("update.zig");
const runtimes = @import("runtimes.zig");
const engine_release = @import("engine_release.zig");
const release_key = @import("update_release_key.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.update);

/// The signed list every release carries.
pub const manifest_name = "zigame-update.json";
/// Where the newest release's list is (GitHub's "latest" skips pre-releases).
pub const latest_manifest_url = runtimes.release_repository ++ "/releases/latest/download/" ++ manifest_name;
/// The built-in public key; empty in a build without one.
pub const public_key: []const u8 = release_key.public_key;
/// The folder beside (or inside) an install that holds staging, the previous
/// version and the markers.
pub const work_dir_name = ".zigame-update";
/// The file an MSI install carries beside the program: `{"zigame_install":1,"kind":"msi"}`.
pub const install_marker_name = "zigame-install.json";
/// Both licences every download carries beside the program.
pub const licence_names = [_][]const u8{ "LICENSE", "THIRD_PARTY_NOTICES.md" };
/// The requests' only `user-agent`: no version, no id.
pub const user_agent = "zigame-update/1";
/// How long one download may take: the largest is about 220 MB.
pub const budget_ms: u32 = 30 * 60 * 1000;
/// Markers in the work folder.
pub const pending_name = "pending.json";
pub const previous_name = "previous.json";
pub const trial_name = "trial.json";
pub const went_back_name = "went_back.json";
pub const stage_lock_name = "stage.lock";
pub const in_use_lock_name = "in-use.lock";
/// Folders in the work folder.
pub const staged_dir_name = "staged";
pub const previous_dir_name = "previous";
/// Format marker of every file this module writes.
pub const format_version: u32 = 1;
/// Largest marker read back.
const max_marker_bytes = 16 * 1024;

pub const Version = engine_release.Version;

// ─── Kinds of install ────────────────────────────────────────────────────────

/// How this copy of zigame was installed, which decides what an update
/// downloads and what it replaces.
pub const Kind = enum {
    /// `zigame/zigame.exe` from the zip, anywhere the person put it.
    windows_folder,
    /// The per-user MSI, in `%LOCALAPPDATA%\Programs\zigame` (its folder holds
    /// `zigame-install.json`).
    windows_msi,
    /// `zigame.app`, wherever the person dragged it.
    macos_app,
    /// The AppImage file (`$APPIMAGE`).
    linux_appimage,
    /// `zigame/zigame` from the tarball.
    linux_folder,

    /// The key of this kind's download in `zigame-update.json`.
    pub fn targetKey(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "windows-x86_64-zip",
            .windows_msi => "windows-x86_64-msi",
            .macos_app => "macos-aarch64-app",
            .linux_appimage => "linux-x86_64-appimage",
            .linux_folder => "linux-x86_64-tar",
        };
    }

    /// The release asset that key names.
    pub fn assetName(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "zigame-windows-x86_64.zip",
            .windows_msi => "zigame-windows-x86_64.msi",
            .macos_app => "zigame-macos-aarch64.app.tar.gz",
            .linux_appimage => "zigame-linux-x86_64.AppImage",
            .linux_folder => "zigame-linux-x86_64.tar.gz",
        };
    }

    /// The machine a kind's download runs on.
    pub fn target(self: Kind) runtimes.Target {
        return switch (self) {
            .windows_folder, .windows_msi => .windows_x86_64,
            .macos_app => .macos_aarch64,
            .linux_appimage, .linux_folder => .linux_x86_64,
        };
    }

    /// The program's file name inside the download.
    pub fn programName(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder, .windows_msi => "zigame.exe",
            .macos_app, .linux_appimage, .linux_folder => "zigame",
        };
    }

    /// The words a person reads for it.
    pub fn noun(self: Kind) []const u8 {
        return switch (self) {
            .windows_folder => "the zigame folder",
            .windows_msi => "the installed zigame (MSI)",
            .macos_app => "zigame.app",
            .linux_appimage => "the AppImage",
            .linux_folder => "the zigame folder",
        };
    }

    /// Every kind's key, for the release side.
    pub const all = [_]Kind{ .windows_folder, .windows_msi, .macos_app, .linux_appimage, .linux_folder };
};

/// Why this copy does not update itself; it shows the newer version's page
/// instead.
pub const NotHere = enum {
    /// Not one of the layouts a download makes: a build from source, a bare
    /// runtime, a package manager's copy.
    other_layout,
    /// The layout is a download's, but for another machine than the one
    /// running it.
    other_machine,
    /// The folder the swap writes in is not this person's to write.
    not_writable,
    /// This build carries no update key.
    no_key,

    pub fn describe(self: NotHere) []const u8 {
        return switch (self) {
            .other_layout => "this copy of zigame was not installed from a zigame download, so it updates by hand",
            .other_machine => "this copy of zigame is not a download for this machine",
            .not_writable => "the folder this copy of zigame is in cannot be written by you, so it updates by hand",
            .no_key => "this build of zigame has no update key, so it updates by hand",
        };
    }
};

/// One installed copy of zigame. Every path is absolute and owned.
pub const Install = struct {
    kind: Kind,
    /// The folder the swapped entries are in: the install folder, or the
    /// folder holding the `.app` or the AppImage.
    parent: []u8,
    /// What a swap exchanges inside `parent`, in order (the program last).
    /// Borrowed names (`licence_names`, the program's name) or `entry_name`.
    entries: [3][]const u8,
    entry_count: u8,
    /// The `.app`'s or the AppImage's own file name (a person may rename it).
    entry_name: []u8,
    /// Staging, the previous version and the markers.
    work: []u8,
    /// What starts this copy again.
    launch: []u8,

    pub fn names(self: *const Install) []const []const u8 {
        return self.entries[0..self.entry_count];
    }

    /// The program inside a set of entries (`<set>/<entry>/Contents/MacOS/zigame`
    /// for an app). Caller frees.
    pub fn programIn(self: *const Install, allocator: Allocator, set: []const u8) ![]u8 {
        return switch (self.kind) {
            .macos_app => std.fs.path.join(allocator, &.{ set, self.entry_name, "Contents", "MacOS", "zigame" }),
            .linux_appimage => std.fs.path.join(allocator, &.{ set, self.entry_name }),
            .windows_folder, .windows_msi, .linux_folder => std.fs.path.join(allocator, &.{ set, self.kind.programName() }),
        };
    }

    /// What a staged set is checked by: the program, or for an MSI install the
    /// `.msi` itself (it is installed by Windows Installer, not swapped).
    pub fn stagedProgram(self: *const Install, allocator: Allocator, set: []const u8) ![]u8 {
        if (self.kind == .windows_msi) return std.fs.path.join(allocator, &.{ set, Kind.windows_msi.assetName() });
        return self.programIn(allocator, set);
    }

    /// `<work>/<name>`. Caller frees.
    pub fn workPath(self: *const Install, allocator: Allocator, name: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.work, name });
    }

    pub fn deinit(self: *Install, allocator: Allocator) void {
        allocator.free(self.parent);
        allocator.free(self.entry_name);
        allocator.free(self.work);
        allocator.free(self.launch);
        self.* = undefined;
    }
};

/// What `detect` found.
pub const Found = union(enum) {
    install: Install,
    none: NotHere,

    pub fn deinit(self: *Found, allocator: Allocator) void {
        switch (self.*) {
            .install => |*install| install.deinit(allocator),
            .none => {},
        }
    }
};

/// The environment `detect` reads.
pub const Env = struct {
    /// `$APPIMAGE`: the AppImage file the runtime mounted.
    appimage: ?[]const u8 = null,
    /// `$APPDIR`: where it is mounted.
    appdir: ?[]const u8 = null,
    /// `%LOCALAPPDATA%`: where an MSI install keeps its work folder.
    local_app_data: ?[]const u8 = null,

    /// This process's.
    pub fn ofProcess(map: *const std.process.Environ.Map) Env {
        return .{ .appimage = map.get("APPIMAGE"), .appdir = map.get("APPDIR"), .local_app_data = map.get("LOCALAPPDATA") };
    }
};

/// Which install `exe_path` (absolute, the running program) belongs to, on
/// `os`. Reads the folder around it, and makes and deletes one probe file to
/// learn whether it may write there.
pub fn detect(allocator: Allocator, io: std.Io, os: runtimes.Os, exe_path: []const u8, env: Env) !Found {
    if (!std.fs.path.isAbsolute(exe_path)) return .{ .none = .other_layout };
    const found = switch (os) {
        .macos => try detectApp(allocator, exe_path),
        .linux => (try detectAppImage(allocator, io, exe_path, env)) orelse try detectFolder(allocator, io, .linux_folder, exe_path, env),
        .windows => try detectFolder(allocator, io, .windows_folder, exe_path, env),
    };
    var result = found;
    switch (result) {
        .none => return result,
        .install => |install| {
            if (install.kind.target().os() != os) {
                result.deinit(allocator);
                return .{ .none = .other_machine };
            }
            if (!canWrite(allocator, io, install.parent)) {
                result.deinit(allocator);
                return .{ .none = .not_writable };
            }
            return result;
        },
    }
}

/// `detect` for the running process, with its key: null `public_key` is the
/// built-in one.
pub fn detectSelf(allocator: Allocator, io: std.Io, env: Env) !Found {
    if (public_key.len == 0) return .{ .none = .no_key };
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return .{ .none = .other_layout };
    const os: runtimes.Os = switch (builtin.os.tag) {
        .windows => .windows,
        .macos => .macos,
        .linux => .linux,
        else => return .{ .none = .other_machine },
    };
    // The download is for one architecture per system.
    const machine_ok = switch (builtin.os.tag) {
        .macos => builtin.cpu.arch == .aarch64,
        else => builtin.cpu.arch == .x86_64,
    };
    if (!machine_ok) return .{ .none = .other_machine };
    return detect(allocator, io, os, buffer[0..length], env);
}

/// Whether this process may create files in `folder`: a file made and deleted
/// at once (a permission check alone is not enough on Windows, whose access
/// check ignores the folder's ACL).
fn canWrite(allocator: Allocator, io: std.Io, folder: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ folder, ".zigame-update-probe" }) catch return false;
    defer allocator.free(path);
    var file = Dir.cwd().createFile(io, path, .{}) catch return false;
    file.close(io);
    Dir.cwd().deleteFile(io, path) catch {};
    return true;
}

/// `<anything>.app/Contents/MacOS/<program>`.
fn detectApp(allocator: Allocator, exe_path: []const u8) !Found {
    const macos_dir = std.fs.path.dirname(exe_path) orelse return .{ .none = .other_layout };
    if (!std.mem.eql(u8, std.fs.path.basename(macos_dir), "MacOS")) return .{ .none = .other_layout };
    const contents = std.fs.path.dirname(macos_dir) orelse return .{ .none = .other_layout };
    if (!std.mem.eql(u8, std.fs.path.basename(contents), "Contents")) return .{ .none = .other_layout };
    const app = std.fs.path.dirname(contents) orelse return .{ .none = .other_layout };
    if (!std.mem.endsWith(u8, app, ".app")) return .{ .none = .other_layout };
    const parent = std.fs.path.dirname(app) orelse return .{ .none = .other_layout };
    return .{ .install = try single(allocator, .macos_app, parent, std.fs.path.basename(app), exe_path) };
}

/// The AppImage runtime's `$APPIMAGE`, when this program runs from its mount.
fn detectAppImage(allocator: Allocator, io: std.Io, exe_path: []const u8, env: Env) !?Found {
    const image = env.appimage orelse return null;
    const mount = env.appdir orelse return null;
    if (!std.fs.path.isAbsolute(image) or mount.len == 0) return null;
    if (!std.mem.startsWith(u8, exe_path, mount) or exe_path.len <= mount.len or !std.fs.path.isSep(exe_path[mount.len])) return null;
    const stat = Dir.cwd().statFile(io, image, .{}) catch return null;
    if (stat.kind != .file) return null;
    const parent = std.fs.path.dirname(image) orelse return null;
    return .{ .install = try single(allocator, .linux_appimage, parent, std.fs.path.basename(image), image) };
}

fn single(allocator: Allocator, kind: Kind, parent: []const u8, entry: []const u8, launch: []const u8) !Install {
    const owned_parent = try allocator.dupe(u8, parent);
    errdefer allocator.free(owned_parent);
    const entry_name = try allocator.dupe(u8, entry);
    errdefer allocator.free(entry_name);
    const work = try std.fs.path.join(allocator, &.{ parent, work_dir_name });
    errdefer allocator.free(work);
    const owned_launch = try allocator.dupe(u8, launch);
    var install: Install = .{
        .kind = kind,
        .parent = owned_parent,
        .entries = undefined,
        .entry_count = 1,
        .entry_name = entry_name,
        .work = work,
        .launch = owned_launch,
    };
    install.entries[0] = install.entry_name;
    return install;
}

/// `zigame[.exe]` with both licences beside it: the zip's or the tarball's
/// folder, or the MSI's when the marker says so.
fn detectFolder(allocator: Allocator, io: std.Io, kind: Kind, exe_path: []const u8, env: Env) !Found {
    if (!std.mem.eql(u8, std.fs.path.basename(exe_path), kind.programName())) return .{ .none = .other_layout };
    const folder = std.fs.path.dirname(exe_path) orelse return .{ .none = .other_layout };
    for (licence_names) |licence| {
        const path = try std.fs.path.join(allocator, &.{ folder, licence });
        defer allocator.free(path);
        Dir.cwd().access(io, path, .{}) catch return .{ .none = .other_layout };
    }
    const effective: Kind = if (kind == .windows_folder and isMsiFolder(allocator, io, folder)) .windows_msi else kind;
    const parent = try allocator.dupe(u8, folder);
    errdefer allocator.free(parent);
    const entry_name = try allocator.dupe(u8, effective.programName());
    errdefer allocator.free(entry_name);
    const work = if (effective == .windows_msi)
        if (env.local_app_data) |base| try std.fs.path.join(allocator, &.{ base, "zigame", "update" }) else try std.fs.path.join(allocator, &.{ folder, work_dir_name })
    else
        try std.fs.path.join(allocator, &.{ folder, work_dir_name });
    errdefer allocator.free(work);
    const launch = try allocator.dupe(u8, exe_path);
    var install: Install = .{
        .kind = effective,
        .parent = parent,
        .entries = undefined,
        .entry_count = 3,
        .entry_name = entry_name,
        .work = work,
        .launch = launch,
    };
    install.entries = .{ licence_names[0], licence_names[1], install.entry_name };
    return .{ .install = install };
}

/// The folder holds `zigame-install.json` saying `"kind": "msi"`.
fn isMsiFolder(allocator: Allocator, io: std.Io, folder: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ folder, install_marker_name }) catch return false;
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_marker_bytes)) catch return false;
    defer allocator.free(bytes);
    const Marker = struct { zigame_install: u32 = 0, kind: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Marker, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return parsed.value.zigame_install == format_version and std.mem.eql(u8, parsed.value.kind, "msi");
}

/// What the MSI marker file says, as the release writes it.
pub const install_marker_json = "{\"zigame_install\":1,\"kind\":\"msi\"}\n";

// ─── Checking a staged app (macOS) ───────────────────────────────────────────

/// What a staged `zigame.app` must pass before it is ever swapped in: its
/// signature intact (`codesign --verify --strict --deep`), Gatekeeper's
/// approval (`spctl --assess --type execute`), and the same team as the
/// running app when that one is signed. A test hands in its own.
pub const AppCheck = struct {
    context: ?*anyopaque = null,
    run: *const fn (context: ?*anyopaque, allocator: Allocator, io: std.Io, staged_app: []const u8, current_app: []const u8) AppCheckError!void,

    /// The real tools, by their absolute paths.
    pub const system: AppCheck = .{ .run = systemCheck };
};

pub const AppCheckError = error{
    /// `codesign` refused the staged app's signature.
    SignatureInvalid,
    /// Gatekeeper would not open it.
    GatekeeperRefused,
    /// Signed by another team than the running app.
    OtherTeam,
    /// The tools could not run (not a Mac).
    ToolsMissing,
    OutOfMemory,
};

const codesign_path = "/usr/bin/codesign";
const spctl_path = "/usr/sbin/spctl";

fn systemCheck(_: ?*anyopaque, allocator: Allocator, io: std.Io, staged_app: []const u8, current_app: []const u8) AppCheckError!void {
    if (builtin.os.tag != .macos) return error.ToolsMissing;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verified = runTool(arena, io, &.{ codesign_path, "--verify", "--strict", "--deep", staged_app }) catch return error.ToolsMissing;
    if (!verified.ok) {
        log.warn("{s}: codesign refused it: {s}", .{ staged_app, verified.output });
        return error.SignatureInvalid;
    }
    const assessed = runTool(arena, io, &.{ spctl_path, "--assess", "--type", "execute", staged_app }) catch return error.ToolsMissing;
    if (!assessed.ok) {
        log.warn("{s}: Gatekeeper refused it: {s}", .{ staged_app, assessed.output });
        return error.GatekeeperRefused;
    }
    const current_team = teamOf(arena, io, current_app);
    if (current_team.len == 0) return; // the running app is unsigned (a development copy)
    const staged_team = teamOf(arena, io, staged_app);
    if (!std.mem.eql(u8, current_team, staged_team)) {
        log.warn("{s}: signed by team {s}, the running app by {s}", .{ staged_app, staged_team, current_team });
        return error.OtherTeam;
    }
}

/// `TeamIdentifier=` from `codesign -dv`, or "" for an unsigned or ad-hoc app.
fn teamOf(arena: Allocator, io: std.Io, app: []const u8) []const u8 {
    const shown = runTool(arena, io, &.{ codesign_path, "-dv", "--verbose=2", app }) catch return "";
    return teamIdentifier(shown.output);
}

/// The team in `codesign -dv`'s words: "" when it says "not set" or nothing.
pub fn teamIdentifier(output: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        const prefix = "TeamIdentifier=";
        if (!std.mem.startsWith(u8, trimmed, prefix)) continue;
        const team = trimmed[prefix.len..];
        if (std.mem.eql(u8, team, "not set")) return "";
        return team;
    }
    return "";
}

const Ran = struct { ok: bool, output: []const u8 };

fn runTool(arena: Allocator, io: std.Io, argv: []const []const u8) !Ran {
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    const output = try std.mem.concat(arena, u8, &.{ result.stdout, result.stderr });
    return .{ .ok = ok, .output = std.mem.trim(u8, output, " \r\n") };
}

// ─── The release list ────────────────────────────────────────────────────────

/// What `stage` concluded. Only `staged` changed anything on disk.
pub const Outcome = enum {
    /// A newer version is downloaded, checked and waiting for the swap.
    staged,
    /// The newest release is this version (or older).
    up_to_date,
    /// The newest release is the version that went back by itself.
    skipped,
    /// This build has no update key.
    no_key,
    /// The list could not be fetched (offline, a timeout, no such file).
    unreachable_list,
    /// The list carries no signature.
    unsigned,
    /// The list's signature does not match the built-in key.
    bad_signature,
    /// The list is not one this zigame reads.
    malformed,
    /// The list names no download for this kind of install.
    no_download,
    /// A URL in the list is not `https://`.
    insecure_url,
    /// Another zigame is staging into the same folder right now.
    busy,
    /// The download stopped early or could not be fetched.
    download_failed,
    /// The download could not be written (a full disk, or more bytes than the list says).
    write_failed,
    /// The download's size is not the list's.
    size_mismatch,
    /// The download's SHA-256 is not the list's.
    digest_mismatch,
    /// What arrived does not hold this kind's program.
    not_a_program,
    /// macOS: the staged app's signature or Gatekeeper refused it.
    app_refused,

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .staged => "downloaded and checked; it is installed when zigame next starts",
            .up_to_date => "this is the newest zigame",
            .skipped => "the newest zigame is the version that did not start here, so it is not installed again",
            .no_key => NotHere.no_key.describe(),
            .unreachable_list => "couldn't reach GitHub for the release's update list",
            .unsigned => "the release's update list is not signed, so nothing was downloaded",
            .bad_signature => "the release's update list is not signed with zigame's key, so nothing was downloaded",
            .malformed => "the release's update list could not be read",
            .no_download => "the release has no download for this kind of install",
            .insecure_url => "the release's update list names a download that is not https",
            .busy => "another zigame is downloading this update right now",
            .download_failed => "the download stopped before it finished",
            .write_failed => "the download could not be saved: the disk may be full",
            .size_mismatch => "the download's size is not the one the signed list gives, so it was deleted",
            .digest_mismatch => "the download's SHA-256 is not the one the signed list gives, so it was deleted",
            .not_a_program => "the download does not hold zigame for this install",
            .app_refused => "the downloaded zigame.app's signature was refused, so it was deleted",
        };
    }
};

/// What `stage` did: the outcome and the version it is about.
pub const Staged = struct {
    outcome: Outcome,
    /// The release's version ("" before the list was read).
    version: Version = .{},
};

pub const StageOptions = struct {
    allocator: Allocator,
    io: std.Io,
    fetcher: update.Fetcher,
    install: *const Install,
    public_key: []const u8 = public_key,
    current_version: []const u8 = version_mod.engine,
    manifest_url: []const u8 = latest_manifest_url,
    /// A version not to install: the one that went back by itself.
    skip: []const u8 = "",
    /// macOS: what a staged app must pass; null is `AppCheck.system`.
    app_check: ?AppCheck = null,
};

/// **Download, check and stage** the newest release for this install. The
/// list is verified against the built-in key before anything in it is read;
/// the download is checked against the list's size and digest before it is
/// unpacked; the program inside is checked before the marker is written.
/// Never an error: whatever fails is an `Outcome` and leaves nothing behind.
pub fn stage(options: StageOptions) Staged {
    const allocator = options.allocator;
    if (options.public_key.len == 0) return .{ .outcome = .no_key };
    var checked = update.check(.{
        .allocator = allocator,
        .fetcher = options.fetcher,
        .url = options.manifest_url,
        .public_key = options.public_key,
        .current_version = options.current_version,
        .target_key = options.install.kind.targetKey(),
    });
    defer checked.deinit();
    // Nothing in a list is believed before its signature is: not even the
    // version a report names.
    const verified = checked.signature == .verified;
    if (verified and !isEditorList(&checked.manifest.?)) return .{ .outcome = .malformed };
    const release_version: Version = if (verified) .of(checked.version()) else .{};
    const outcome: Outcome = switch (checked.outcome) {
        .available => .staged,
        .up_to_date => .up_to_date,
        .no_public_key, .disabled => .no_key,
        .unreachable_manifest => .unreachable_list,
        .unsigned => .unsigned,
        .bad_signature => .bad_signature,
        .malformed => .malformed,
        .no_target => .no_download,
        .insecure_url => .insecure_url,
        .busy => .busy,
        .not_staged => .download_failed,
    };
    if (outcome != .staged) return .{ .outcome = outcome, .version = release_version };
    // A version that is not one this module keeps is not installed.
    if (!engine_release.validVersion(checked.version())) return .{ .outcome = .malformed };
    if (options.skip.len > 0 and std.mem.eql(u8, checked.version(), options.skip)) return .{ .outcome = .skipped, .version = release_version };
    const target = checked.target.?;
    const done = stageTarget(options, target, checked.version()) catch |err| {
        log.warn("update {s} not staged: {s}", .{ checked.version(), @errorName(err) });
        return .{ .outcome = outcomeOf(err), .version = release_version };
    };
    return .{ .outcome = done, .version = release_version };
}

/// The signed member that makes a list zigame's own: a game's `latest.json`
/// has the same shape, and a list made for one never installs as the other.
pub const product_member = "product";
pub const product_name = "zigame";

fn isEditorList(manifest: *const update.Manifest) bool {
    const root = switch (manifest.parsed.value) {
        .object => |map| map,
        else => return false,
    };
    const value = root.get(product_member) orelse return false;
    return switch (value) {
        .string => |text| std.mem.eql(u8, text, product_name),
        else => false,
    };
}

fn outcomeOf(err: anyerror) Outcome {
    return switch (err) {
        error.Busy => .busy,
        error.FetchFailed, error.Timeout, error.BadUrl => .download_failed,
        error.WriteFailed, error.NoSpaceLeft, error.DiskQuota => .write_failed,
        error.SizeMismatch => .size_mismatch,
        error.DigestMismatch => .digest_mismatch,
        error.SignatureInvalid, error.GatekeeperRefused, error.OtherTeam, error.ToolsMissing => .app_refused,
        error.InsecureUrl => .insecure_url,
        else => .not_a_program,
    };
}

const StageError = error{ Busy, SizeMismatch, DigestMismatch, NotAProgram, InsecureUrl };

fn stageTarget(options: StageOptions, target: update.Target, release: []const u8) !Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    if (target.size == 0 or target.size > update.max_artefact_bytes) return error.SizeMismatch;
    if (!update.isSecureUrl(target.url)) return error.InsecureUrl;

    try Dir.cwd().createDirPath(io, install.work);
    var lock = (try takeLock(allocator, io, install.work, stage_lock_name, .exclusive)) orelse return error.Busy;
    defer lock.close(io);

    const staged_root = try std.fs.path.join(allocator, &.{ install.work, staged_dir_name });
    defer allocator.free(staged_root);
    // One staged version at a time: an older one is out of date now.
    try Dir.cwd().deleteTree(io, staged_root);
    const version_dir = try std.fs.path.join(allocator, &.{ staged_root, release });
    defer allocator.free(version_dir);
    try Dir.cwd().createDirPath(io, version_dir);
    errdefer Dir.cwd().deleteTree(io, staged_root) catch {};
    // A marker left by an older staging names what was just deleted.
    clearMarker(allocator, io, install, pending_name);

    const download_path = try std.fs.path.join(allocator, &.{ version_dir, "download" });
    defer allocator.free(download_path);
    var received: u64 = 0;
    const digest = update.downloadCounting(allocator, io, options.fetcher, target, download_path, &received) catch |err| {
        // The size guard stops a download past the list's size with a failed
        // write: a download longer than the list says, not a full disk.
        if (received > target.size) return error.SizeMismatch;
        return err;
    };
    const stat = try Dir.cwd().statFile(io, download_path, .{});
    if (stat.size != target.size) {
        log.warn("{s}: {d} bytes, the signed list says {d}", .{ target.url, stat.size, target.size });
        return error.SizeMismatch;
    }
    if (!std.ascii.eqlIgnoreCase(&digest, target.sha256)) {
        log.warn("{s}: sha256 {s}, the signed list says {s}", .{ target.url, digest, target.sha256 });
        return error.DigestMismatch;
    }

    const set = try std.fs.path.join(allocator, &.{ version_dir, "set" });
    defer allocator.free(set);
    try unpack(allocator, io, install, download_path, version_dir, set);
    Dir.cwd().deleteFile(io, download_path) catch {};

    const program = try install.stagedProgram(allocator, set);
    defer allocator.free(program);
    try checkProgram(io, install.kind, program);
    if (install.kind == .macos_app) {
        const staged_app = try std.fs.path.join(allocator, &.{ set, install.entry_name });
        defer allocator.free(staged_app);
        const current_app = try std.fs.path.join(allocator, &.{ install.parent, install.entry_name });
        defer allocator.free(current_app);
        const check = options.app_check orelse AppCheck.system;
        try check.run(check.context, allocator, io, staged_app, current_app);
    }

    const program_digest = try update.hashFile(allocator, io, program);
    const program_stat = try Dir.cwd().statFile(io, program, .{});
    try writeMarker(allocator, io, install, pending_name, Pending{
        .zigame_engine_update = format_version,
        .version = release,
        .kind = @tagName(install.kind),
        .sha256 = &program_digest,
        .size = program_stat.size,
    });
    log.info("zigame {s} staged in {s}", .{ release, version_dir });
    return .staged;
}

/// Turn the download into the set of entries the swap exchanges, in `set`.
fn unpack(allocator: Allocator, io: std.Io, install: *const Install, download_path: []const u8, version_dir: []const u8, set: []const u8) !void {
    switch (install.kind) {
        .linux_appimage, .windows_msi => {
            try Dir.cwd().createDirPath(io, set);
            const name = if (install.kind == .windows_msi) Kind.windows_msi.assetName() else install.entry_name;
            const into = try std.fs.path.join(allocator, &.{ set, name });
            defer allocator.free(into);
            try Dir.cwd().rename(download_path, Dir.cwd(), into, io);
        },
        .linux_folder, .macos_app => {
            const unpacked = try std.fs.path.join(allocator, &.{ version_dir, "unpacked" });
            defer allocator.free(unpacked);
            // `unpackTarGz` tells a gzip by the name.
            const archive_path = try std.fmt.allocPrint(allocator, "{s}.tar.gz", .{download_path});
            defer allocator.free(archive_path);
            try Dir.cwd().rename(download_path, Dir.cwd(), archive_path, io);
            defer Dir.cwd().deleteFile(io, archive_path) catch {};
            _ = try update.unpackTarGz(allocator, io, archive_path, unpacked);
            try adoptUnpacked(allocator, io, install, unpacked, set);
        },
        .windows_folder => {
            const unpacked = try std.fs.path.join(allocator, &.{ version_dir, "unpacked" });
            defer allocator.free(unpacked);
            try Dir.cwd().createDirPath(io, unpacked);
            try unzip(allocator, io, download_path, unpacked);
            try adoptUnpacked(allocator, io, install, unpacked, set);
        },
    }
}

/// The download's own top folder (`zigame/` or `zigame.app/`) becomes `set`,
/// with the app named as the installed one is.
fn adoptUnpacked(allocator: Allocator, io: std.Io, install: *const Install, unpacked: []const u8, set: []const u8) !void {
    switch (install.kind) {
        .macos_app => {
            const app = try std.fs.path.join(allocator, &.{ unpacked, "zigame.app" });
            defer allocator.free(app);
            const stat = Dir.cwd().statFile(io, app, .{}) catch return error.NotAProgram;
            if (stat.kind != .directory) return error.NotAProgram;
            try Dir.cwd().createDirPath(io, set);
            const into = try std.fs.path.join(allocator, &.{ set, install.entry_name });
            defer allocator.free(into);
            try Dir.cwd().rename(app, Dir.cwd(), into, io);
        },
        else => {
            const folder = try std.fs.path.join(allocator, &.{ unpacked, "zigame" });
            defer allocator.free(folder);
            for (install.names()) |name| {
                const path = try std.fs.path.join(allocator, &.{ folder, name });
                defer allocator.free(path);
                Dir.cwd().access(io, path, .{}) catch return error.NotAProgram;
            }
            try Dir.cwd().rename(folder, Dir.cwd(), set, io);
        },
    }
    Dir.cwd().deleteTree(io, unpacked) catch {};
}

fn unzip(allocator: Allocator, io: std.Io, zip_path: []const u8, destination: []const u8) !void {
    const buffer = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(buffer);
    var file = try Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);
    var reader = file.reader(io, buffer);
    var into = try Dir.cwd().openDir(io, destination, .{});
    defer into.close(io);
    std.zip.extract(into, &reader, .{}) catch return error.NotAProgram;
}

/// The program is this kind's executable format (an MSI is an OLE file): a
/// release that attached the wrong file under a key is refused even though its
/// digest matches the list.
fn checkProgram(io: std.Io, kind: Kind, program: []const u8) !void {
    var head: [8]u8 = @splat(0);
    {
        var file = Dir.cwd().openFile(io, program, .{}) catch return error.NotAProgram;
        defer file.close(io);
        _ = file.readPositionalAll(io, &head, 0) catch return error.NotAProgram;
    }
    const ok = switch (kind) {
        .windows_msi => std.mem.eql(u8, &head, &ole_magic),
        else => runtimes.formatOfBytes(&head) == kind.target().format(),
    };
    if (!ok) return error.NotAProgram;
}

/// The first bytes of an OLE compound file (an `.msi`).
pub const ole_magic = [8]u8{ 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1 };

// ─── Markers ─────────────────────────────────────────────────────────────────

/// `<work>/pending.json`: what the next swap puts in place.
pub const Pending = struct {
    zigame_engine_update: u32 = 0,
    version: []const u8 = "",
    /// `Kind`'s tag.
    kind: []const u8 = "",
    /// SHA-256 (hex) and size of the program inside it: the swap checks both
    /// again, because anything could write in the work folder in between.
    sha256: []const u8 = "",
    size: u64 = 0,
    /// Going back to the kept previous version (`previous/`), not forward to
    /// `staged/<version>/set/`.
    back: bool = false,
    /// Swaps begun with this marker: a swap that a crash interrupted twice is
    /// not tried a third time.
    attempts: u32 = 0,
};

/// `<work>/previous.json`: the version `previous/` holds.
pub const Previous = struct {
    zigame_engine_previous: u32 = 0,
    version: []const u8 = "",
    sha256: []const u8 = "",
    size: u64 = 0,
};

/// `<work>/trial.json`: a version on trial after a swap, and how many starts
/// have not yet lasted.
pub const Trial = struct {
    zigame_engine_trial: u32 = 0,
    version: []const u8 = "",
    starts: u32 = 0,
};

/// `<work>/went_back.json`: the version that did not start, and the one
/// running again; the editor says so once.
pub const WentBack = struct {
    zigame_engine_went_back: u32 = 0,
    from: []const u8 = "",
    to: []const u8 = "",
    /// The editor said so once.
    shown: bool = false,
};

/// Write `value` as `<work>/<name>`, through a temporary file and a rename so a
/// crash leaves the old marker or the new one, never half of one.
pub fn writeMarker(allocator: Allocator, io: std.Io, install: *const Install, name: []const u8, value: anytype) !void {
    try Dir.cwd().createDirPath(io, install.work);
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{ .whitespace = .indent_2 });
    defer allocator.free(bytes);
    const path = try install.workPath(allocator, name);
    defer allocator.free(path);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(temporary);
    try Dir.cwd().writeFile(io, .{ .sub_path = temporary, .data = bytes });
    try Dir.cwd().rename(temporary, Dir.cwd(), path, io);
}

/// Read `<work>/<name>` as `T`, or null when it is missing or not one this
/// module wrote (a damaged marker is the same as none).
pub fn readMarker(comptime T: type, allocator: Allocator, io: std.Io, install: *const Install, name: []const u8) ?std.json.Parsed(T) {
    const path = install.workPath(allocator, name) catch return null;
    defer allocator.free(path);
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_marker_bytes)) catch return null;
    defer allocator.free(bytes);
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

pub fn clearMarker(allocator: Allocator, io: std.Io, install: *const Install, name: []const u8) void {
    const path = install.workPath(allocator, name) catch return;
    defer allocator.free(path);
    Dir.cwd().deleteFile(io, path) catch {};
}

/// The version the previous folder holds, when it is complete. Caller frees
/// through the returned `Parsed`.
pub fn previousVersion(allocator: Allocator, io: std.Io, install: *const Install) ?std.json.Parsed(Previous) {
    var parsed = readMarker(Previous, allocator, io, install, previous_name) orelse return null;
    if (parsed.value.zigame_engine_previous != format_version or !engine_release.validVersion(parsed.value.version)) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

// ─── Locks ───────────────────────────────────────────────────────────────────

/// `<work>/<name>` opened and locked, or null when another process holds an
/// incompatible lock. The operating system lets go when the process ends,
/// however it ends.
pub fn takeLock(allocator: Allocator, io: std.Io, work: []const u8, name: []const u8, mode: std.Io.File.Lock) !?std.Io.File {
    try Dir.cwd().createDirPath(io, work);
    const path = try std.fs.path.join(allocator, &.{ work, name });
    defer allocator.free(path);
    var file = try Dir.cwd().createFile(io, path, .{ .truncate = false });
    errdefer file.close(io);
    if (!try file.tryLock(io, mode)) {
        file.close(io);
        return null;
    }
    return file;
}

test {
    _ = @import("update_engine_tests.zig");
}
