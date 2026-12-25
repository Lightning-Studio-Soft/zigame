//! `zigame build` — a project becomes a folder someone can double-click.
//!
//! ```
//! <out>/<Name>/
//!   <Name>.exe            a copy of the running zigame executable
//!   zigame-launch.json    what it plays and in what window (launch.zig)
//!   THIRD_PARTY_NOTICES.md, zigame-LICENSE.txt   the licences (notices.zig)
//!   game/                 the project: project.json, scenes/, scripts/, assets/ ...
//! ```
//!
//! There is no compilation step: the engine binary already holds the renderer,
//! the scripting runtime and the standalone loop, so packaging is a validated
//! copy. It follows that the copy is exactly the binary that made it — same
//! platform, same architecture (docs/PACKAGING.md).
//!
//! The rules that matter, each covered by a test:
//!   * a project that fails `zigame check` is not packaged (`Report` says why);
//!   * `.zigame/`, `.git/`, `dist/`, the agent CLIs' folders, `AGENTS.md` and
//!     `.mcp.json` stay behind — the bundle carries the game, not the workshop;
//!   * so does every `.env`: it is where many tools look for their keys;
//!   * a rebuild replaces the folder's contents, so stale files disappear, and
//!     nothing outside the bundle folder is ever deleted;
//!   * a folder that is not a previous bundle is never emptied.
const std = @import("std");
const cook_assets = @import("cook_assets.zig");
const copy_file = @import("../util/copy_file.zig");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const validate = @import("../project/validate.zig");
const api = @import("../ops/api.zig");
const launch_mod = @import("launch.zig");
const name_mod = @import("name.zig");
const single_file_mod = @import("single_file.zig");
const update_mod = @import("update.zig");
const sign_mod = @import("manifest_sign.zig");
const targz_mod = @import("targz.zig");
const runtimes_mod = @import("runtimes.zig");
const signing_mod = @import("signing.zig");
const pe_subsystem = @import("pe_subsystem.zig");
const strip_mod = @import("strip.zig");
const native_mod = @import("../native/native.zig");
const notices_mod = @import("notices.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// Where bundles go when `--out` is not given, project-relative.
pub const default_out_dir = "dist";

/// The project folder inside the bundle.
pub const game_dir = launch_mod.default_project_dir;

/// Longest window title taken from `project.json`.
pub const max_title_len = manifest_mod.Window.max_title_bytes;

/// Longest validated game version in project.json.
pub const max_version_len = manifest_mod.metadata_settings.max_version_bytes;

/// Base name of the scratch tarball `--update` builds when there is no
/// `--single-file` artefact to publish instead (`emitUpdate`); deleted once
/// `update.emit` has copied it to its published name.
const update_scratch_name = "bundle" ++ update_mod.bundle_extension;

/// Top-level project entries the bundle never carries: engine cache, version
/// control, previous bundles, the agent files a shipped game has no use for (an
/// agent CLI's settings can hold a server's key), and `.github/` (the "Publish
/// from GitHub" workflow is the workshop's too).
pub const skipped_top_level = [_][]const u8{
    ".zigame",
    ".git",
    default_out_dir,
    ".claude",
    "AGENTS.md",
    ".mcp.json",
    ".github",
    ".codex",
    ".gemini",
    ".agents",
    ".agent",
    "_agents",
    "_agent",
    ".antigravity",
};

/// Those of them whose names a game may have given a folder of its own.
const maybe_the_games = [_][]const u8{ "_agents", "_agent" };

/// Entries skipped at every depth (a nested cache or repository is never game data).
pub const skipped_anywhere = [_][]const u8{ ".zigame", ".git" };

/// File kinds skipped at every depth: a signing certificate, which holds a
/// private key. Blender's `.blend` files are skipped too (`isSkipped`): the art
/// a game's GLBs were exported from, which the engine cannot read.
pub const skipped_extensions = [_][]const u8{ ".pfx", ".p12" };

/// What stands behind `.env.` in the name of a file that says which keys there
/// are, holds none, and is made to be shared.
const shared_env = [_][]const u8{ "example", "sample", "template", "dist", "defaults" };

/// Deepest directory nesting copied; a symlink loop stops here instead of
/// filling the disk.
pub const max_depth: usize = 32;

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// The project to package (absolute or cwd-relative).
    project_dir: []const u8,
    /// Parent folder of the bundle; null means `<project>/dist`.
    out_dir: ?[]const u8 = null,
    /// Overrides the project's name for the folder, the executable and the
    /// window title (sanitised either way — `name.zig`).
    name: ?[]const u8 = null,
    /// The executable to copy; null means the running one.
    executable: ?[]const u8 = null,
    /// Customize the copied Windows PE: its icon and version resources (on a
    /// Windows host, for this machine's own bundle) and its subsystem, which
    /// becomes GUI on every host so a double-clicked game opens no console
    /// (`pe_subsystem.zig`). A launcher that cannot be made a GUI program is
    /// refused. Off only for a stand-in launcher that is not a real PE (tests).
    customize_windows_executable: bool = true,
    /// Carry each model's detail levels and the compressed form of its
    /// material pictures, so the game never makes them (`cook_assets.zig`).
    cook_assets: bool = cook_assets.by_default,
    /// Also write `<out>/<Name>-single/<Name>.exe`: the same bundle as one
    /// file, the payload appended to the launcher (`single_file.zig`).
    /// The folder bundle is built either way — it is what the
    /// single file is made from.
    single_file: bool = false,
    /// Also publish `<out>/<Name>-update/latest.json`, naming this build as an
    /// update (`update.zig`, the rule (5)): the single-file executable
    /// when `single_file` is set, otherwise a fresh `.tar.gz` of the folder
    /// bundle. Signed when `<project_dir>/.zigame/update-key.secret` exists
    /// (`manifest_sign.zig`); unsigned and logged otherwise. Null publishes
    /// nothing, and the launch file's `version` is still written either way.
    update_url: ?[]const u8 = null,
    /// The platform the bundle is for; null is this machine.
    /// Another platform needs `executable` to be THAT platform's launcher
    /// (`runtimes.ensure`), which is checked, and puts the bundle under
    /// `<out>/<target key>/<Name>/` so it never lands on this machine's own.
    target: ?runtimes_mod.Target = null,
    /// The platform this machine is: `target` equal to it is a normal build.
    /// A test pretends, so the layout it checks is the same on every host.
    host: ?runtimes_mod.Target = runtimes_mod.Target.host(),
    /// Sign what the build made with the person's own signing setup
    /// (`signing.zig`) — AFTER the single file's payload is
    /// appended and BEFORE `--update` publishes it. `.none`, the
    /// default, signs nothing and reports nothing; the CLI and `/publish`
    /// pass `.{ .source = .user }`.
    signing: signing_mod.Setup = .{},
    /// The manifest's `notes` with `update_url` (the release's changelog,
    /// `/publish`).
    update_notes: []const u8 = "",
    /// The manifest target the artefact is published under; null is this
    /// machine's own (`update.hostTargetKey`). `/publish` names the target's.
    update_target_key: ?[]const u8 = null,
    /// What the project's own Zig (`src/root.zig`) may do in this build:
    /// the CLI and `/publish` pass `.untrusted` for a project the person has
    /// not trusted, and it is refused before anything is compiled or written.
    native: NativeCode = .build,
};

/// A project's own Zig in a build (the rule (9); trust is required on the desktop too). The browser build takes the same answer.
pub const NativeCode = enum {
    /// Compiled for the build's target (a desktop bundle carries the library,
    /// a browser build links it into the module): a project the person trusts.
    build,
    /// Refused with `untrusted_native_sentence`: a project the person has not
    /// trusted builds none of its code (docs/PRIVACY.md -> "Trusting a project").
    untrusted,
};

/// The refusal `NativeCode.untrusted` gives, desktop and browser alike.
pub const untrusted_native_sentence = "this project is not trusted on this machine, so its Zig code (src/) is never built: only the person can trust it (\"Trust this project\" on the card the chat shows when the project opens, or `--trust` on the command line)";

/// What the build produced. Every string is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// Absolute path of the bundle folder.
    root: []u8,
    /// The sanitised name (folder, executable and default window title).
    name: []u8,
    /// File name of the copied executable inside the bundle.
    executable_name: []u8,
    executable_bytes: u64,
    /// Files and bytes under `game/`.
    game_files: usize,
    game_bytes: u64,
    /// How much of it is detail levels and compressed textures
    /// (`cook_assets.zig`).
    cooked_bytes: u64 = 0,
    /// Everything in the bundle, the executable and the launch file included.
    total_files: usize,
    total_bytes: u64,
    /// The window the launch file asks for (what the CLI prints back).
    width: u32,
    height: u32,
    fullscreen: bool,
    /// Present when `--single-file` was asked for.
    single_file: ?SingleFile = null,
    /// Present when `--update <base-url>` was asked for.
    update: ?update_mod.Emitted = null,
    /// One line per executable signing looked at: signed, or why not (empty
    /// with `Options.signing = .none`).
    signing: signing_mod.Report = .{},
    /// What happened to the launcher's debug information (`strip.zig`):
    /// removed unless `publish.keep_debug_symbols` keeps it.
    debug_info: strip_mod.Outcome = .{ .none = .unknown },

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.root);
        self.allocator.free(self.name);
        self.allocator.free(self.executable_name);
        if (self.single_file) |*single| self.allocator.free(single.path);
        if (self.update) |*published| published.deinit();
        self.signing.deinit(self.allocator);
        self.* = undefined;
    }
};

/// The one-file build beside the folder one.
pub const SingleFile = struct {
    /// Absolute path of the executable that carries the whole game.
    path: []u8,
    /// Its size: launcher + payload + trailer.
    total_bytes: u64,
    /// The appended payload alone.
    payload_bytes: u64,
    /// Files inside the payload.
    files: usize,
    /// The payload's id — the extraction folder is `<Name>-<id>`.
    id: [single_file_mod.id_hex_len]u8,
};

/// Where `build` puts the project's diagnostics. Always filled (warnings
/// included, so a successful build can still print them); on
/// `error.ProjectInvalid` it holds the errors that refused the build.
pub const Report = struct {
    diagnostics: []api.Diagnostic = &.{},
    /// On `error.SigningFailed`: what went wrong, in the signing tool's own
    /// words when a tool said it (owned).
    signing_failure: ?[]u8 = null,

    pub fn deinit(self: *Report, allocator: Allocator) void {
        validate.freeDiagnostics(allocator, self.diagnostics);
        self.diagnostics = &.{};
        if (self.signing_failure) |message| allocator.free(message);
        self.signing_failure = null;
    }
};

/// The failures this module names itself; the rest come from the file system.
pub const Error = error{
    /// `zigame check` reported errors — see the `Report`.
    ProjectInvalid,
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
    /// The name is a reserved Windows device name (CON, NUL, COM1 …).
    ReservedName,
    /// The output folder would contain the project it packages.
    OutputContainsProject,
    /// The output folder exists, holds files, and is not a previous bundle.
    OutputNotEmpty,
    /// The project tree is nested deeper than `max_depth` (or loops).
    TooDeep,
    /// The OS does not let a process learn its own path (pass `executable`).
    ExePathUnavailable,
    /// `--update` was asked for and the project has no signing key. Publishing
    /// an unsigned manifest is not a lesser version of publishing: a game with
    /// a key ignores it, and a game without one accepts anybody's.
    NoSigningKey,
    /// `target` is set and `executable` is not that platform's executable
    /// (PE / ELF / Mach-O, `runtimes.formatOfFile`): a Windows `.exe` must
    /// never ship as a Linux or macOS game.
    LauncherNotForTarget,
    /// `--update` for a platform this machine is not: an update is published
    /// from that platform (or the GitHub workflow), where its artefact is built.
    CrossTargetUpdate,
};

/// Package `options.project_dir`. `report` (optional) receives the project's
/// diagnostics; free it with `Report.deinit`.
pub fn build(options: Options, report: ?*Report) !Result {
    const allocator = options.allocator;
    const io = options.io;

    var project = try project_mod.Project.open(allocator, options.project_dir);
    defer project.deinit();
    if (options.native == .untrusted and native_mod.compiler.hasSource(io, project.root)) {
        try refuseUntrusted(allocator, report);
        return Error.ProjectInvalid;
    }
    try checkProject(allocator, io, &project, report);
    const metadata = try project.manifest().metadataSettings();
    const icons: ?BundleIcons = if (metadata.icon.len > 0) try BundleIcons.prepare(allocator, &project, metadata.icon) else null;
    defer if (icons) |value| value.deinit(allocator);

    var name_buffer: [name_mod.max_len]u8 = undefined;
    const sanitised = name_mod.sanitize(&name_buffer, options.name orelse project.manifest().name);
    if (sanitised.len == 0) return Error.EmptyName;
    if (name_mod.isReserved(sanitised)) return Error.ReservedName;

    // Another platform's bundle: its launcher must be that platform's
    // executable (checked before anything is written, like the signing key below),
    // and an update for it is published where it is built.
    const cross_target: ?runtimes_mod.Target = if (options.target) |wanted|
        (if (wanted == options.host) null else wanted)
    else
        null;
    if (options.target) |wanted| {
        if (cross_target != null and options.update_url != null) return Error.CrossTargetUpdate;
        if (options.executable) |launcher| {
            if (try runtimes_mod.formatOfFile(io, launcher) != wanted.format()) return Error.LauncherNotForTarget;
        } else if (cross_target != null) return Error.LauncherNotForTarget;
    }

    // The `--update` signing key is resolved BEFORE anything is written: a
    // corrupt (not merely absent) secret file must fail the build loudly
    // rather than quietly publish an unsigned manifest
    // (`manifest_sign.loadSecret`'s own contract), an ABSENT one fails it too
    // (an unsigned manifest is ignored by a game that has the key and accepted
    // from anybody by a game that does not — `update.zig`'s security notes),
    // and an `http://` base URL is refused outright. Doing it here means a
    // refused build leaves no half-written bundle behind.
    const key: ?sign_mod.Ed25519.KeyPair = if (options.update_url) |base| blk: {
        if (!update_mod.isSecureUrl(base)) return update_mod.EmitError.InsecureUpdateUrl;
        break :blk (try sign_mod.loadSecret(allocator, io, project.root)) orelse return Error.NoSigningKey;
    } else null;

    // The launcher to copy, and whether it is a Windows one (named for the
    // platform it runs on: a Linux or macOS launcher has no `.exe`, whatever
    // machine packaged it).
    var exe_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe_path = options.executable orelse blk: {
        const length = std.process.executablePath(io, &exe_path_buffer) catch return Error.ExePathUnavailable;
        break :blk exe_path_buffer[0..length];
    };
    const executable_extension = if (options.target) |wanted| wanted.extension() else std.fs.path.extension(exe_path);
    const windows_launcher = options.customize_windows_executable and std.ascii.eqlIgnoreCase(executable_extension, ".exe");
    // A player's Windows executable is a GUI program (`pe_subsystem.zig`): a
    // launcher that cannot become one is refused before anything is written.
    if (windows_launcher) _ = try pe_subsystem.checkFile(io, exe_path);

    const root = try bundleRoot(allocator, io, &project, options.out_dir, cross_target, sanitised);
    errdefer allocator.free(root);
    if (containsPath(root, project.root)) return Error.OutputContainsProject;

    // Validate signing setup (including that no `.pfx` lives inside `project.root`)
    // before creating `root` or copying any project files into `dist/`.
    var signer = try signing_mod.Signer.init(allocator, io, options.signing, project.root);
    defer signer.deinit();
    signer.ready() catch |err| {
        if (err == error.SigningFailed) {
            if (report) |slot| slot.signing_failure = signer.takeFailure();
        }
        return err;
    };

    try prepareRoot(io, root);

    // 1. The executable, renamed after the game (its `.exe` suffix kept).
    const executable_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ sanitised, executable_extension });
    errdefer allocator.free(executable_name);
    var executable_bytes = try copyInto(allocator, io, exe_path, root, executable_name);
    // The launcher's debug information stays behind unless the project keeps
    // it (`strip.zig`, docs/PACKAGING.md -> "Debug information"): a Linux
    // zigame is ~140 MB of DWARF around ~50 MB of program. First, so the
    // stamp, the single file's payload, the update artefact and signing all
    // start from the stripped copy.
    const keep_debug = if (project.manifest().publish) |publish| publish.keep_debug_symbols else false;
    const debug_info: strip_mod.Outcome = if (keep_debug) .kept else stripped: {
        const copied_path = try std.fs.path.join(allocator, &.{ root, executable_name });
        defer allocator.free(copied_path);
        const outcome = try strip_mod.stripFile(allocator, io, copied_path);
        switch (outcome) {
            .stripped => |done| executable_bytes = done.after,
            .unchanged => |reason| log.warn("the launcher keeps its debug information: {s}", .{reason}),
            .kept, .none => {},
        }
        break :stripped outcome;
    };
    {
        const copied_path = try std.fs.path.join(allocator, &.{ root, executable_name });
        defer allocator.free(copied_path);
        signer.signMacLauncher(copied_path) catch |err| {
            if (err == error.SigningFailed) {
                if (report) |slot| slot.signing_failure = signer.takeFailure();
            }
            return err;
        };
    }
    if (windows_launcher) {
        const copied_path = try std.fs.path.join(allocator, &.{ root, executable_name });
        defer allocator.free(copied_path);
        // Icon and version: this machine's Win32 resource API, on a bundle
        // for this machine (a cross build comes from another host's runtime).
        if (@import("builtin").os.tag == .windows and cross_target == null) {
            try @import("windows_resources.zig").stamp(allocator, copied_path, sanitised, metadata, if (icons) |value| value.ico else null);
        }
        // Then the subsystem, on every host: console (3) becomes GUI (2), so a
        // double-clicked game opens no console window beside it. After the
        // stamp (which rewrites the file), before the single file's payload
        // and before signing — every artefact below is this copy.
        _ = try pe_subsystem.makeFileGui(io, copied_path);
        const copied_file = try Dir.cwd().openFile(io, copied_path, .{});
        defer copied_file.close(io);
        executable_bytes = (try copied_file.stat(io)).size;
    }
    var icon_bytes: usize = 0;
    if (icons) |value| {
        inline for (.{ "png", "ico", "icns" }) |format| {
            const bytes = @field(value, format);
            const path = try std.fs.path.join(allocator, &.{ root, "icon." ++ format });
            defer allocator.free(path);
            try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
            icon_bytes += bytes.len;
        }
    }

    // 2. The project, minus the workshop (`skipped_*`).
    const game_root = try std.fs.path.join(allocator, &.{ root, game_dir });
    defer allocator.free(game_root);
    var totals = Totals{};
    try copyProject(io, project.root, game_root, root, &totals);
    // …with what its first load would make of it (`cook_assets.zig`):
    const made = if (options.cook_assets) try cook_assets.cookInto(allocator, io, project.root, game_root) else cook_assets.Report{};
    totals.files += made.files;
    totals.bytes += made.bytes;
    if (made.bytes > 0) {
        var size: [32]u8 = undefined;
        log.info("{s} of detail levels and compressed textures made for the game", .{humanSize(&size, made.bytes)});
    }
    // …plus its native code built for the bundle's platform (D30 (9)): the
    // launched game loads `game/.native/` and never looks for a compiler.
    if (try packageNative(allocator, io, &project, game_root, options.target orelse options.host, report)) |bytes| {
        totals.files += 1;
        totals.bytes += bytes;
    }
    // …and whose work it uses, beside the executable where a player looks:
    // `CREDITS.md` made fresh from `credits.json` (docs/ASSETS.md -> "Credits
    // and licences"). `check` already refused a broken one.
    const credits_bytes = try writeCredits(allocator, io, &project, root);
    // …and the licences of what the executable itself is built from
    // (docs/PACKAGING.md -> "Licences and notices").
    const notices = try notices_mod.writeInto(allocator, io, root);

    // 3. What to play, and in what window — plus the version (always) and the
    // updater block (only with `--update`), both `launch_mod.Config` fields
    // the updater reads at the game's own next start (`update.zig`).
    const window = readWindow(allocator, io, &project);
    const version = metadata.version;

    var public_key_text: sign_mod.PublicText = undefined;
    const public_key: []const u8 = if (key) |pair| blk: {
        public_key_text = sign_mod.publicText(pair);
        break :blk &public_key_text;
    } else "";

    var manifest_url_buffer: ?[]u8 = null;
    defer if (manifest_url_buffer) |buf| allocator.free(buf);
    const update_block: ?launch_mod.Config.Update = if (options.update_url) |base| blk: {
        const trimmed = std.mem.trimEnd(u8, base, "/");
        manifest_url_buffer = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed, update_mod.manifest_name });
        break :blk .{ .url = manifest_url_buffer.?, .public_key = public_key };
    } else null;

    const launch_json = try launch_mod.render(allocator, .{
        .project = game_dir,
        .title = if (window.title().len > 0) window.title() else sanitised,
        .width = window.width,
        .height = window.height,
        .fullscreen = window.fullscreen,
        .vsync = window.vsync,
        .version = version,
        .engine = manifest_mod.engine_version,
        .author = metadata.author,
        .icon = metadata.icon,
        .update = update_block,
    });
    defer allocator.free(launch_json);
    const launch_path = try std.fs.path.join(allocator, &.{ root, launch_mod.file_name });
    defer allocator.free(launch_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = launch_path, .data = launch_json });

    // 4. Optionally the same bundle as one file (the folder is its source).
    var single = if (options.single_file)
        try packSingleFile(allocator, io, root, sanitised, executable_name)
    else
        null;
    errdefer if (single) |*built| allocator.free(built.path);

    // 5. Sign what was built with the person's own setup: the payload is
    // already in place (D15 — Authenticode hashes trailing data), and nothing
    // is published yet, so `latest.json` names the signed bytes. The single
    // file was packed from the UNSIGNED launcher above; the folder's copy is
    // signed on its own.
    signBuilt(&signer, root, executable_name, sanitised, if (single) |*built| built else null) catch |err| {
        if (err == error.SigningFailed) {
            if (report) |slot| slot.signing_failure = signer.takeFailure();
        }
        return err;
    };
    if (signer.active()) executable_bytes = try fileSize(allocator, io, root, executable_name);

    // 6. Optionally publish a signed `latest.json` naming this build
    // (the rule (5)): the single-file executable when there is one,
    // otherwise a fresh `.tar.gz` of the folder bundle just written.
    const update_result: ?update_mod.Emitted = if (options.update_url) |base| blk: {
        const out_parent = std.fs.path.dirname(root) orelse return Error.OutputContainsProject;
        break :blk try emitUpdate(.{
            .allocator = allocator,
            .io = io,
            .out_parent = out_parent,
            .bundle_root = root,
            .name = sanitised,
            .executable_name = executable_name,
            .version = version,
            .base_url = base,
            .key = key,
            .single = single,
            .notes = options.update_notes,
            .target_key = options.update_target_key,
        });
    } else null;
    errdefer if (update_result) |*published| @constCast(published).deinit();

    // No "packaged X" log line: the caller reports the build (the CLI prints a
    // summary), and a shipped tool that says the same thing twice is noise.
    const owned_name = try allocator.dupe(u8, sanitised);
    errdefer allocator.free(owned_name);
    return .{
        .allocator = allocator,
        .root = root,
        .name = owned_name,
        .executable_name = executable_name,
        .executable_bytes = executable_bytes,
        .game_files = totals.files,
        .game_bytes = totals.bytes,
        .cooked_bytes = made.bytes,
        .total_files = totals.files + 2 + @as(u32, if (icons != null) 3 else 0) + @as(u32, if (credits_bytes != null) 1 else 0) + notices.files,
        .total_bytes = totals.bytes + executable_bytes + launch_json.len + icon_bytes + (credits_bytes orelse 0) + notices.bytes,
        .width = window.width,
        .height = window.height,
        .fullscreen = window.fullscreen,
        .single_file = single,
        .update = update_result,
        .signing = signer.takeReport(),
        .debug_info = debug_info,
    };
}

/// Sign the folder's launcher and the single file (when there is one), then
/// re-measure the single file: a signature makes it longer.
fn signBuilt(signer: *signing_mod.Signer, root: []const u8, executable_name: []const u8, display_name: []const u8, single: ?*SingleFile) !void {
    if (!signer.active()) return;
    const allocator = signer.allocator;
    const launcher = try std.fs.path.join(allocator, &.{ root, executable_name });
    defer allocator.free(launcher);
    try signer.signWindows(launcher, display_name);
    if (single) |built| {
        try signer.signWindows(built.path, display_name);
        built.total_bytes = (try Dir.cwd().statFile(signer.io, built.path, .{})).size;
    }
}

fn fileSize(allocator: Allocator, io: std.Io, directory: []const u8, file_name: []const u8) !u64 {
    const path = try std.fs.path.join(allocator, &.{ directory, file_name });
    defer allocator.free(path);
    return (try Dir.cwd().statFile(io, path, .{})).size;
}

/// What `emitUpdate` needs: everything `update.emit` wants, plus what decides
/// which artefact is published (the single-file executable, or a scratch
/// `.tar.gz` of the folder bundle built just for this).
const EmitUpdateOptions = struct {
    allocator: Allocator,
    io: std.Io,
    /// The folder `<out>/<Name>-update/` is written beside (`update.dir_suffix`).
    out_parent: []const u8,
    /// The finished folder bundle (`<out>/<Name>/`) — the source of the
    /// scratch tarball when there is no single-file artefact.
    bundle_root: []const u8,
    name: []const u8,
    /// The bundle's own launcher, mode 0755 in the tarball even on Windows.
    executable_name: []const u8,
    version: []const u8,
    base_url: []const u8,
    key: ?sign_mod.Ed25519.KeyPair,
    single: ?SingleFile,
    notes: []const u8 = "",
    target_key: ?[]const u8 = null,
};

fn emitUpdate(options: EmitUpdateOptions) !update_mod.Emitted {
    const allocator = options.allocator;
    const io = options.io;
    const update_dir = try std.fmt.allocPrint(allocator, "{s}{c}{s}{s}", .{
        options.out_parent,
        std.fs.path.sep,
        options.name,
        update_mod.dir_suffix,
    });
    defer allocator.free(update_dir);

    var scratch: ?[]u8 = null;
    defer if (scratch) |path| {
        Dir.cwd().deleteFile(io, path) catch {};
        allocator.free(path);
    };

    const artefact_path: []const u8, const kind: update_mod.Kind = if (options.single) |built| .{ built.path, .single_file } else blk: {
        try Dir.cwd().createDirPath(io, update_dir);
        const tarball = try std.fs.path.join(allocator, &.{ update_dir, update_scratch_name });
        scratch = tarball;
        _ = try targz_mod.write(allocator, io, options.bundle_root, tarball, .{
            .prefix = options.name,
            .executable_name = options.executable_name,
            .others_in = update_mod.beside_dir,
            .kept_at_root = &.{ options.executable_name, launch_mod.file_name },
        });
        break :blk .{ tarball, .bundle };
    };

    return update_mod.emit(.{
        .allocator = allocator,
        .io = io,
        .out_dir = update_dir,
        .name = options.name,
        .version = options.version,
        .base_url = options.base_url,
        .artefact_path = artefact_path,
        .kind = kind,
        .key = options.key,
        .notes = options.notes,
        .target_key = options.target_key,
    });
}

/// Generated before replacing a previous bundle: a bad image or allocation
/// failure must not discard a successful build.
const BundleIcons = struct {
    png: []u8,
    ico: []u8,
    icns: []u8,

    fn prepare(allocator: Allocator, project: *const project_mod.Project, path: []const u8) !BundleIcons {
        var image = try @import("../project/icon.zig").load(allocator, project, path);
        defer image.deinit(allocator);
        const formats = @import("icon_formats.zig");
        const png_bytes = try formats.pngAt(allocator, image, 256);
        errdefer allocator.free(png_bytes);
        const ico_bytes = try formats.ico(allocator, image);
        errdefer allocator.free(ico_bytes);
        const icns_bytes = try formats.icns(allocator, image);
        return .{ .png = png_bytes, .ico = ico_bytes, .icns = icns_bytes };
    }

    fn deinit(self: BundleIcons, allocator: Allocator) void {
        allocator.free(self.png);
        allocator.free(self.ico);
        allocator.free(self.icns);
    }
};

/// `<out>/<Name>-single/<Name>.exe`: the copied launcher with the bundle's
/// `zigame-launch.json` and `game/` appended (docs/PACKAGING.md → "One file").
/// A sibling of the folder bundle rather than a file inside it, so zipping or
/// copying either one never drags the other along.
fn packSingleFile(
    allocator: Allocator,
    io: std.Io,
    root: []const u8,
    bundle_name: []const u8,
    executable_name: []const u8,
) !SingleFile {
    const parent = std.fs.path.dirname(root) orelse return Error.OutputContainsProject;
    const folder = try std.fmt.allocPrint(allocator, "{s}{s}", .{ bundle_name, single_file_mod.dir_suffix });
    defer allocator.free(folder);
    const directory = try std.fs.path.join(allocator, &.{ parent, folder });
    defer allocator.free(directory);
    try Dir.cwd().createDirPath(io, directory);
    // The licences go beside the one file too: it is the same binary.
    _ = try notices_mod.writeInto(allocator, io, directory);

    const out_path = try std.fs.path.join(allocator, &.{ directory, executable_name });
    errdefer allocator.free(out_path);
    const host = try std.fs.path.join(allocator, &.{ root, executable_name });
    defer allocator.free(host);

    const packed_file = try single_file_mod.pack(.{
        .allocator = allocator,
        .io = io,
        .host = host,
        .bundle_root = root,
        .launch_file = launch_mod.file_name,
        .game_dir = game_dir,
        .out_path = out_path,
    });
    var single = SingleFile{
        .path = out_path,
        .total_bytes = packed_file.total_bytes,
        .payload_bytes = packed_file.payload_bytes,
        .files = packed_file.files,
        .id = undefined,
    };
    @memcpy(&single.id, packed_file.id());
    return single;
}

/// Validate the project and refuse the build on any error diagnostic. The
/// registry knows every script's declared fields (`scripting/fields_registry`),
/// as the editor's `check` does: a scene storing a `Script` field's value is a
/// scene, not a typo (a platformer's coins are). A project's native
/// components are part of what its scenes may say too, so `src/` is built
/// for this machine and registered into the same registry; a build that fails
/// refuses the bundle with its `path:line` errors.
fn checkProject(allocator: Allocator, io: std.Io, project: *const project_mod.Project, report: ?*Report) !void {
    var fields: @import("../scripting/fields_registry.zig").FieldsRegistry = undefined;
    try fields.init(allocator, project.root);
    defer fields.deinit();
    // Destroyed before the registry is freed (defers run last-first); nothing
    // reads its entries between.
    const native = try native_mod.Native.create(allocator, io, project.root, .build);
    defer if (native) |loaded| loaded.destroy();
    if (native) |loaded| loaded.start(&fields.registry);
    const generic = try validate.validateProject(allocator, project, &fields.registry);
    const diagnostics = if (native) |loaded| blk: {
        errdefer validate.freeDiagnostics(allocator, generic);
        const built = try loaded.diagnose(allocator);
        break :blk try joinDiagnostics(allocator, built, generic);
    } else generic;
    const ok = validate.isOk(diagnostics);
    if (report) |slot| {
        slot.diagnostics = diagnostics;
    } else {
        validate.freeDiagnostics(allocator, diagnostics);
    }
    if (!ok) return Error.ProjectInvalid;
}

/// `first` then `second` in one slice (both taken over; freed on error).
pub fn joinDiagnostics(allocator: Allocator, first: []api.Diagnostic, second: []api.Diagnostic) ![]api.Diagnostic {
    if (first.len == 0) {
        allocator.free(first);
        return second;
    }
    const all = allocator.alloc(api.Diagnostic, first.len + second.len) catch |err| {
        validate.freeDiagnostics(allocator, first);
        validate.freeDiagnostics(allocator, second);
        return err;
    };
    @memcpy(all[0..first.len], first);
    @memcpy(all[first.len..], second);
    allocator.free(first);
    allocator.free(second);
    return all;
}

/// The `zig -target` a bundle's native library is built for: the platform's
/// triple on the baseline CPU (a player's machine is not this one).
pub fn nativeTarget(target: ?runtimes_mod.Target) native_mod.compiler.Target {
    const wanted = target orelse return .{ .baseline_cpu = true };
    return switch (wanted) {
        .windows_x86_64 => .{ .triple = "x86_64-windows-gnu", .os = .windows, .baseline_cpu = true },
        .linux_x86_64 => .{ .triple = "x86_64-linux-gnu", .os = .linux, .baseline_cpu = true },
        .macos_aarch64 => .{ .triple = "aarch64-macos", .os = .macos, .baseline_cpu = true },
    };
}

/// Build the project's native code for `target` into `<game_root>/.native/`
/// (D30 (9)); the library's size, or null for a project without `src/root.zig`.
/// A build that fails is `ProjectInvalid` with its diagnostics in `report`.
/// `CREDITS.md` at the bundle's root, made from the project's `credits.json`
/// (docs/ASSETS.md -> "Credits and licences"); null when it credits nothing.
fn writeCredits(allocator: Allocator, io: std.Io, project: *const project_mod.Project, root: []const u8) !?u64 {
    const credits_mod = @import("../assets/credits.zig");
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(allocator, project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("{s}: {s}; the bundle carries no CREDITS.md", .{ credits_mod.file_name, diag.message() });
            return null;
        },
    };
    defer credits.deinit();
    if (credits.entries.items.len == 0) return null;
    const text = try credits.renderMarkdown(allocator, project.manifest().name);
    defer allocator.free(text);
    const path = try std.fs.path.join(allocator, &.{ root, credits_mod.markdown_name });
    defer allocator.free(path);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    return text.len;
}

fn packageNative(allocator: Allocator, io: std.Io, project: *const project_mod.Project, game_root: []const u8, target: ?runtimes_mod.Target, report: ?*Report) !?u64 {
    const compiler = native_mod.compiler;
    if (!compiler.hasSource(io, project.root)) return null;
    const native_target = nativeTarget(target);
    const found = try compiler.find(allocator, io, .{});
    const compiler_path = switch (found) {
        .found => |hit| hit.path,
        .missing => |missing| {
            defer allocator.free(missing.report);
            try reportOne(allocator, report, "native code needs Zig {s} to build for the bundle and none was found:\n{s}", .{ compiler.pinned_version, missing.report });
            return Error.ProjectInvalid;
        },
    };
    defer allocator.free(compiler_path);
    const hash = try compiler.sourceHash(allocator, io, project.root, native_target);
    var outcome = try compiler.build(.{
        .allocator = allocator,
        .io = io,
        .project_root = project.root,
        .compiler = compiler_path,
        .target = native_target,
        .hash = hash,
    });
    defer outcome.deinit(allocator);
    if (!outcome.ok) {
        if (report) |slot| {
            validate.freeDiagnostics(allocator, slot.diagnostics);
            slot.diagnostics = outcome.diagnostics;
            outcome.diagnostics = &.{};
        }
        return Error.ProjectInvalid;
    }
    const folder = try std.fs.path.join(allocator, &.{ game_root, native_mod.prebuilt_dir });
    defer allocator.free(folder);
    try Dir.cwd().createDirPath(io, folder);
    return try copyInto(allocator, io, outcome.library_path.?, folder, native_mod.library.fileName(native_target.os));
}

/// `untrusted_native_sentence` as the report's one error, about `src/root.zig`.
fn refuseUntrusted(allocator: Allocator, report: ?*Report) !void {
    log.err("{s}", .{untrusted_native_sentence});
    const slot = report orelse return;
    const message = try allocator.dupe(u8, untrusted_native_sentence);
    errdefer allocator.free(message);
    const path = try allocator.dupe(u8, native_mod.compiler.root_file);
    errdefer allocator.free(path);
    const list = try allocator.alloc(api.Diagnostic, 1);
    list[0] = .{ .severity = .err, .message = message, .path = path };
    validate.freeDiagnostics(allocator, slot.diagnostics);
    slot.diagnostics = list;
}

/// Replace the report's diagnostics with one error.
fn reportOne(allocator: Allocator, report: ?*Report, comptime format: []const u8, args: anytype) !void {
    const slot = report orelse return;
    const message = try std.fmt.allocPrint(allocator, format, args);
    errdefer allocator.free(message);
    const list = try allocator.alloc(api.Diagnostic, 1);
    list[0] = .{ .severity = .err, .message = message, .path = null };
    validate.freeDiagnostics(allocator, slot.diagnostics);
    slot.diagnostics = list;
}

/// `<out>/<Name>`, absolute — or `<out>/<target key>/<Name>` for a platform
/// this machine is not, so a cross build never replaces this machine's own
/// bundle and each platform's artefacts sit beside its own bundle. The parent is
/// created first so it can be canonicalised, which is what makes "does it
/// contain the project?" a real test.
fn bundleRoot(allocator: Allocator, io: std.Io, project: *const project_mod.Project, out_dir: ?[]const u8, cross_target: ?runtimes_mod.Target, bundle_name: []const u8) ![]u8 {
    const base_path = if (out_dir) |given|
        try allocator.dupe(u8, given)
    else
        try std.fs.path.join(allocator, &.{ project.root, default_out_dir });
    defer allocator.free(base_path);
    const parent = if (cross_target) |target|
        try std.fs.path.join(allocator, &.{ base_path, target.key() })
    else
        try allocator.dupe(u8, base_path);
    defer allocator.free(parent);
    try Dir.cwd().createDirPath(io, parent);
    const absolute_parent = try Dir.cwd().realPathFileAlloc(io, parent, allocator);
    defer allocator.free(absolute_parent);
    return std.fs.path.join(allocator, &.{ absolute_parent, bundle_name });
}

/// Empty a previous bundle, or refuse a folder that holds something else.
fn prepareRoot(io: std.Io, root: []const u8) !void {
    const cwd = Dir.cwd();
    if (cwd.access(io, root, .{})) |_| {
        if (isBundle(io, root)) {
            try cwd.deleteTree(io, root);
        } else if (!try isEmptyDir(io, root)) {
            return Error.OutputNotEmpty;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    }
    try cwd.createDirPath(io, root);
}

/// A folder with a launch file in it is one of ours and may be replaced.
fn isBundle(io: std.Io, root: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ root, std.fs.path.sep, launch_mod.file_name }) catch return false;
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn isEmptyDir(io: std.Io, path: []const u8) !bool {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        // Not a directory at all: refuse rather than delete a file.
        error.NotDir => return false,
        else => |other| return other,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    return (try iterator.next(io)) == null;
}

/// True when `path` is `inner` or contains it.
fn containsPath(path: []const u8, inner: []const u8) bool {
    if (inner.len < path.len) return false;
    if (!pathEql(inner[0..path.len], path)) return false;
    if (inner.len == path.len) return true;
    return inner[path.len] == '/' or inner[path.len] == '\\';
}

/// Path comparison: case-insensitive where the file system is.
fn pathEql(left: []const u8, right: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.ascii.eqlIgnoreCase(left, right);
    return std.mem.eql(u8, left, right);
}

const Totals = struct {
    files: usize = 0,
    bytes: u64 = 0,
};

/// The recursive copy's state: what it must never descend into (the bundle
/// itself) and the absolute source path it is currently at.
const Copier = struct {
    io: std.Io,
    /// Absolute bundle folder — skipped if the walk ever reaches it.
    bundle_root: []const u8,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    totals: *Totals,

    fn currentPath(self: *const Copier) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// Append `/name`; false when the path no longer fits.
    fn push(self: *Copier, entry_name: []const u8) bool {
        if (self.path_len + 1 + entry_name.len > self.path_buffer.len) return false;
        self.path_buffer[self.path_len] = std.fs.path.sep;
        @memcpy(self.path_buffer[self.path_len + 1 ..][0..entry_name.len], entry_name);
        self.path_len += 1 + entry_name.len;
        return true;
    }
};

/// Copy the project tree into `destination`, skipping the workshop entries and
/// the bundle itself.
fn copyProject(io: std.Io, source_root: []const u8, destination: []const u8, bundle_root: []const u8, totals: *Totals) !void {
    var copier = Copier{ .io = io, .bundle_root = bundle_root, .totals = totals };
    if (source_root.len > copier.path_buffer.len) return error.NameTooLong;
    @memcpy(copier.path_buffer[0..source_root.len], source_root);
    copier.path_len = source_root.len;

    var source = try Dir.cwd().openDir(io, source_root, .{ .iterate = true });
    defer source.close(io);
    try Dir.cwd().createDirPath(io, destination);
    var target = try Dir.cwd().openDir(io, destination, .{});
    defer target.close(io);
    try copyTree(&copier, source, target, 0);
}

fn copyTree(copier: *Copier, source: Dir, target: Dir, depth: usize) !void {
    const io = copier.io;
    var iterator = source.iterate();
    while (try iterator.next(io)) |entry| {
        if (isSkipped(entry.name, depth)) {
            noteLeftBehind(copier.currentPath(), entry.name, depth);
            continue;
        }
        const restore = copier.path_len;
        defer copier.path_len = restore;
        if (!copier.push(entry.name)) return error.NameTooLong;
        // The bundle may sit inside the project (`<project>/dist/<Name>` does):
        // copying it into itself would never end.
        if (pathEql(copier.currentPath(), copier.bundle_root)) continue;

        switch (entry.kind) {
            .directory => {
                if (depth + 1 >= max_depth) return Error.TooDeep;
                var source_child = try source.openDir(io, entry.name, .{ .iterate = true });
                defer source_child.close(io);
                var target_child = try target.createDirPathOpen(io, entry.name, .{});
                defer target_child.close(io);
                try copyTree(copier, source_child, target_child, depth + 1);
            },
            .file => {
                const stat = try source.statFile(io, entry.name, .{});
                // Permissions come from the source, so an executable stays one.
                try copy_file.copyFile(source, entry.name, target, entry.name, io, .{});
                copier.totals.files += 1;
                copier.totals.bytes += stat.size;
            },
            // Following a directory symlink would need loop detection the copy
            // does not do; say so instead.
            else => log.warn("skipped {s} ({s} is not a regular file)", .{ copier.currentPath(), @tagName(entry.kind) }),
        }
    }
}

/// Whether a build leaves this project entry behind. The folder and the
/// browser's `game.tar` (`web_archive.zig`) both ask here, so they never differ.
pub fn isSkipped(entry_name: []const u8, depth: usize) bool {
    if (isEnv(entry_name)) return true;
    const extension = std.fs.path.extension(entry_name);
    for (skipped_extensions) |skipped| {
        if (std.ascii.eqlIgnoreCase(extension, skipped)) return true;
    }
    // Blender's backups: `hero.blend1`, `hero.blend2`, …
    if (std.ascii.startsWithIgnoreCase(extension, ".blend")) {
        for (extension[".blend".len..]) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
        }
        return true;
    }
    for (skipped_anywhere) |skipped| {
        if (pathEql(entry_name, skipped)) return true;
    }
    if (depth != 0) return false;
    for (skipped_top_level) |skipped| {
        if (pathEql(entry_name, skipped)) return true;
    }
    return false;
}

/// Whether a file or a folder has the name under which many tools look for their
/// keys: `.env`, and `.env.local` and its like, but `.env.example` and the others
/// of `shared_env`. It stays behind at every depth.
pub fn isEnv(entry_name: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(entry_name, ".env")) return false;
    const rest = entry_name[".env".len..];
    if (rest.len == 0) return true;
    if (rest[0] != '.') return false;
    for (shared_env) |shared| if (std.ascii.eqlIgnoreCase(rest[1..], shared)) return false;
    return true;
}

/// Why this entry stays behind, when the game itself may need it and would not
/// find it in its build; null for the rest of what `isSkipped` names.
pub fn whyLeftBehind(entry_name: []const u8, depth: usize) ?[]const u8 {
    if (isEnv(entry_name)) return "it can hold keys (a game that reads it needs a file of another name)";
    if (depth != 0) return null;
    for (maybe_the_games) |name| {
        if (pathEql(entry_name, name)) return "coding agents keep their settings in a folder of this name, and those can hold keys (what the game needs goes into a folder of another name)";
    }
    return null;
}

/// Says that this entry of `folder` stays behind, when the game may need it. That
/// a `.env` does is as it should be, and no warning.
pub fn noteLeftBehind(folder: []const u8, entry_name: []const u8, depth: usize) void {
    const why = whyLeftBehind(entry_name, depth) orelse return;
    const words = "left out of the game: {s}{c}{s}: {s}";
    const about = .{ folder, std.fs.path.sep, entry_name, why };
    if (isEnv(entry_name)) log.info(words, about) else log.warn(words, about);
}

/// Copy one file into `directory` under `file_name`; returns its size.
fn copyInto(allocator: Allocator, io: std.Io, source_path: []const u8, directory: []const u8, file_name: []const u8) !u64 {
    const destination = try std.fs.path.join(allocator, &.{ directory, file_name });
    defer allocator.free(destination);
    const stat = try Dir.cwd().statFile(io, source_path, .{});
    try copy_file.copyFile(Dir.cwd(), source_path, Dir.cwd(), destination, io, .{});
    return stat.size;
}

/// The validated window defaults shared with the standalone host and editor.
pub const Window = struct {
    width: u32 = launch_mod.default_width,
    height: u32 = launch_mod.default_height,
    fullscreen: bool = false,
    vsync: bool = true,
    title_buffer: [max_title_len]u8 = undefined,
    title_len: usize = 0,

    /// The requested caption, or "" for "use the game's name".
    pub fn title(self: *const Window) []const u8 {
        return self.title_buffer[0..self.title_len];
    }

    fn setTitle(self: *Window, text: []const u8) void {
        self.title_len = @min(text.len, self.title_buffer.len);
        @memcpy(self.title_buffer[0..self.title_len], text[0..self.title_len]);
    }
};

/// Read the opened project's canonical settings. Invalid manifests are refused
/// on open; an absent window section retains the established defaults.
pub fn readWindow(allocator: Allocator, io: std.Io, project: *const project_mod.Project) Window {
    _ = allocator;
    _ = io;
    const settings = project.manifest().window orelse manifest_mod.Window{};
    var window = Window{ .width = settings.width, .height = settings.height, .fullscreen = settings.fullscreen, .vsync = settings.vsync };
    window.setTitle(settings.title);
    return window;
}

/// Format a byte count for the build summary ("38.2 MB"). Borrows `buffer`.
pub fn humanSize(buffer: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB" };
    var size: f64 = @floatFromInt(bytes);
    var unit: usize = 0;
    while (size >= 1024 and unit + 1 < units.len) : (unit += 1) size /= 1024;
    const text = if (unit == 0)
        std.fmt.bufPrint(buffer, "{d} {s}", .{ bytes, units[unit] })
    else
        std.fmt.bufPrint(buffer, "{d:.1} {s}", .{ size, units[unit] });
    return text catch "?";
}
