//! **Platform tools** — `ISCC`, `hdiutil` and `appimagetool`, run by `zigame
//! build` where they exist, and the per-platform artefacts for an OS this
//! machine is not (docs/PACKAGING.md → "Platform tools").
//!
//! D15 had `zigame build` write each platform artefact plus the script that
//! finishes it, and run none of the tools. That stays the floor: the `.iss`,
//! `make_dmg.sh` and `make_appimage.sh` are always written. On top of it:
//!
//!   * **a tool that is there is run**, and its artefact is the finished one:
//!     `<Name>-setup.exe` (Inno Setup 6's `ISCC`), `<Name>-<version>.dmg`
//!     (`hdiutil`, macOS only), `<slug>-<version>-<arch>.AppImage`
//!     (`appimagetool`, Linux). Found through `ZIGAME_ISCC` / `ZIGAME_HDIUTIL`
//!     / `ZIGAME_APPIMAGETOOL`, then `PATH`, then where each one's installer
//!     puts it (`find`);
//!   * **a tool that is not there is named**, with where to get it and the
//!     GitHub workflow that has every one (`Tool.hint`) — never a failed build;
//!   * **an artefact for another platform is built around that platform's
//!     runtime** (`runtimes.zig`): `--targz` on Windows is a Linux bundle with
//!     the pinned Linux `zigame` in it, `--mac-app` anywhere is an `.app`
//!     around the pinned macOS one (`buildArtefacts`).
//!
//! A tool's artefact only counts when the tool exited 0 AND the file is there;
//! a stale one from an earlier build is deleted first, so it can never pass for
//! this one. Tests fake every tool with a script that records its argv
//! (`platform_tools_tests.zig`).
const std = @import("std");
const builtin = @import("builtin");
const runtimes = @import("runtimes.zig");
const bundle = @import("bundle.zig");
const inno = @import("inno.zig");
const linux = @import("linux.zig");
const mac_app = @import("mac_app.zig");
const tree = @import("tree.zig");
const metadata = @import("metadata.zig");
const signing = @import("signing.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

const is_windows = builtin.os.tag == .windows;

/// How much of a tool's output a failure keeps for a person to read.
pub const max_output_tail: usize = 2048;

/// The folder `buildDmg` stages the `.app` in (next to it, deleted after).
pub const dmg_stage_name = "dmg-stage";

/// Side of the placeholder icon an AppImage gets when the game has none
/// (`linux.placeholder_icon_size`).
pub const placeholder_icon_size: u32 = linux.placeholder_icon_size;

// ─── The tools ───────────────────────────────────────────────────────────────

/// A platform tool `zigame build` runs when it is there.
pub const Tool = enum {
    /// Inno Setup 6's compiler: `<Name>.iss` → `<Name>-setup.exe`.
    iscc,
    /// macOS's disk-image tool: `<Name>.app` → `<Name>-<version>.dmg`.
    hdiutil,
    /// AppImage's packer: an AppDir → `<slug>-<version>-<arch>.AppImage`.
    appimagetool,

    pub fn displayName(self: Tool) []const u8 {
        return switch (self) {
            .iscc => "ISCC (Inno Setup 6)",
            .hdiutil => "hdiutil",
            .appimagetool => "appimagetool",
        };
    }

    /// The environment variable that names the tool's path outright.
    pub fn overrideVariable(self: Tool) []const u8 {
        return switch (self) {
            .iscc => "ZIGAME_ISCC",
            .hdiutil => "ZIGAME_HDIUTIL",
            .appimagetool => "ZIGAME_APPIMAGETOOL",
        };
    }

    /// One sentence for a person: what is missing and where to get it.
    pub fn hint(self: Tool) []const u8 {
        return switch (self) {
            .iscc => "Inno Setup 6 is not installed, so the .iss was written but not compiled: `winget install JRSoftware.InnoSetup` (or https://jrsoftware.org/isdl.php), then build again or run build-installer.cmd; GitHub's Windows runners have it (zigame publish-workflow)",
            .hdiutil => "hdiutil ships with macOS and exists nowhere else, so this is an unsigned .app with no .dmg: run make_dmg.sh on a Mac, or let GitHub's macOS runner build the .dmg (zigame publish-workflow)",
            .appimagetool => "appimagetool is not installed, so there is no AppImage (the tarball is complete): put it on PATH from https://github.com/AppImage/appimagetool/releases, or run make_appimage.sh on Linux, which fetches it; GitHub's Linux runner does it too (zigame publish-workflow)",
        };
    }

    /// Base names searched on `PATH` (Windows adds `.exe`, `.cmd`, `.bat`).
    fn pathNames(self: Tool) []const []const u8 {
        return switch (self) {
            .iscc => &.{ "ISCC", "iscc" },
            .hdiutil => &.{"hdiutil"},
            .appimagetool => &.{ "appimagetool", "appimagetool-x86_64.AppImage" },
        };
    }
};

/// The environment the tools are found in. `null` fields are unset; tests
/// build one by hand so no real install is ever found by accident.
pub const Env = struct {
    /// `PATH`, in the platform's separator convention.
    path: ?[]const u8 = null,
    /// `ProgramFiles` and `ProgramFiles(x86)` (Windows).
    program_files: ?[]const u8 = null,
    program_files_x86: ?[]const u8 = null,
    /// `LOCALAPPDATA` (Windows): a per-user Inno Setup install.
    local_app_data: ?[]const u8 = null,
    /// `HOME` / `USERPROFILE`.
    home: ?[]const u8 = null,
    /// `XDG_CACHE_HOME`: where `make_appimage.sh` keeps appimagetool.
    xdg_cache_home: ?[]const u8 = null,
    /// `ZIGAME_ISCC`, `ZIGAME_HDIUTIL`, `ZIGAME_APPIMAGETOOL`.
    iscc: ?[]const u8 = null,
    hdiutil: ?[]const u8 = null,
    appimagetool: ?[]const u8 = null,
    /// The root the system's own tools are under (`/usr/bin/hdiutil`): `/`
    /// from `processEnv`, none in an `Env` a test builds, or a Mac would find
    /// its real hdiutil from inside a sandbox (2026-11-11).
    system_root: ?[]const u8 = null,

    fn override(self: Env, tool: Tool) ?[]const u8 {
        return switch (tool) {
            .iscc => self.iscc,
            .hdiutil => self.hdiutil,
            .appimagetool => self.appimagetool,
        };
    }
};

/// The process environment, and the `Env` read out of it.
pub const ProcessEnv = struct {
    map: std.process.Environ.Map,
    env: Env,

    pub fn deinit(self: *ProcessEnv) void {
        self.map.deinit();
    }
};

/// This process's `Env` (the map owns the strings; keep it alive while `env` is used).
pub fn processEnv(allocator: Allocator) !ProcessEnv {
    var result: ProcessEnv = .{ .map = try runtimes.processEnviron().createMap(allocator), .env = .{} };
    const map = &result.map;
    result.env = .{
        .path = map.get("PATH") orelse map.get("Path"),
        .program_files = map.get("ProgramFiles"),
        .program_files_x86 = map.get("ProgramFiles(x86)"),
        .local_app_data = map.get("LOCALAPPDATA"),
        .home = map.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_cache_home = map.get("XDG_CACHE_HOME"),
        .iscc = map.get("ZIGAME_ISCC"),
        .hdiutil = map.get("ZIGAME_HDIUTIL"),
        .appimagetool = map.get("ZIGAME_APPIMAGETOOL"),
        .system_root = "/",
    };
    return result;
}

/// Where `tool` is, or null: its variable, then `PATH`, then where its
/// installer puts it. Caller frees.
pub fn find(allocator: Allocator, io: std.Io, tool: Tool, env: Env) !?[]u8 {
    if (nonEmpty(env.override(tool))) |named| {
        if (std.fs.path.isAbsolute(named) and isFile(io, named)) return try allocator.dupe(u8, named);
        log.warn("{s} names {s}, which is not there", .{ tool.overrideVariable(), named });
    }
    if (nonEmpty(env.path)) |path_list| {
        var entries = std.mem.splitScalar(u8, path_list, if (is_windows) ';' else ':');
        while (entries.next()) |raw| {
            const folder = std.mem.trim(u8, raw, " \t\"");
            if (folder.len == 0 or !std.fs.path.isAbsolute(folder)) continue;
            for (tool.pathNames()) |name| {
                const suffixes: []const []const u8 = if (is_windows) &.{ ".exe", ".cmd", ".bat" } else &.{""};
                for (suffixes) |suffix| {
                    const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, suffix });
                    defer allocator.free(file_name);
                    const candidate = try std.fs.path.join(allocator, &.{ folder, file_name });
                    if (isFile(io, candidate)) return candidate;
                    allocator.free(candidate);
                }
            }
        }
    }
    return findInstalled(allocator, io, tool, env);
}

/// The places each tool's own installer (or our recipe) leaves it.
fn findInstalled(allocator: Allocator, io: std.Io, tool: Tool, env: Env) !?[]u8 {
    var candidates: [6]?[]u8 = @splat(null);
    defer for (candidates) |candidate| if (candidate) |path| allocator.free(path);
    switch (tool) {
        .iscc => {
            // Machine-wide (both Program Files) and the per-user install
            // Inno Setup 6 offers when it is run without administrator rights.
            if (nonEmpty(env.program_files_x86)) |root| candidates[0] = try std.fs.path.join(allocator, &.{ root, inno.compiler_dir_name, inno.compiler_name });
            if (nonEmpty(env.program_files)) |root| candidates[1] = try std.fs.path.join(allocator, &.{ root, inno.compiler_dir_name, inno.compiler_name });
            if (nonEmpty(env.local_app_data)) |root| candidates[2] = try std.fs.path.join(allocator, &.{ root, "Programs", inno.compiler_dir_name, inno.compiler_name });
        },
        .hdiutil => if (builtin.os.tag == .macos) {
            if (nonEmpty(env.system_root)) |root| candidates[0] = try std.fs.path.join(allocator, &.{ root, "usr", "bin", "hdiutil" });
        },
        .appimagetool => {
            if (nonEmpty(env.home)) |home| {
                candidates[0] = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "appimagetool" });
                candidates[1] = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "appimagetool-x86_64.AppImage" });
                candidates[2] = try std.fs.path.join(allocator, &.{ home, "Applications", "appimagetool-x86_64.AppImage" });
            }
            // Where the emitted `make_appimage.sh` downloads it.
            if (nonEmpty(env.xdg_cache_home)) |cache| {
                candidates[3] = try std.fs.path.join(allocator, &.{ cache, "zigame", "appimagetool-x86_64.AppImage" });
            } else if (nonEmpty(env.home)) |home| {
                candidates[3] = try std.fs.path.join(allocator, &.{ home, ".cache", "zigame", "appimagetool-x86_64.AppImage" });
            }
        },
    }
    for (&candidates) |*slot| {
        const path = slot.* orelse continue;
        if (!isFile(io, path)) continue;
        slot.* = null;
        return path;
    }
    return null;
}

// ─── Running a tool ──────────────────────────────────────────────────────────

/// What one run of a tool did. Owned by `allocator`.
pub const Run = struct {
    allocator: Allocator,
    /// The artefact, when the tool exited 0 and it is there.
    artefact: ?[]u8 = null,
    /// The tool's exit code; null when it did not start or was killed.
    exit_code: ?u32 = null,
    /// The end of what it printed (stdout, then stderr), for a person.
    output: []u8 = &.{},

    pub fn ok(self: *const Run) bool {
        return self.artefact != null;
    }

    pub fn deinit(self: *Run) void {
        if (self.artefact) |path| self.allocator.free(path);
        self.allocator.free(self.output);
        self.* = undefined;
    }
};

/// Run `argv` in `cwd` and decide by its exit code and by whether `expected`
/// exists afterwards (a stale copy is deleted before the run). `environ_map`
/// replaces the child's environment when given.
fn runTool(allocator: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, environ_map: ?*const std.process.Environ.Map, expected: []const u8) !Run {
    Dir.cwd().deleteFile(io, expected) catch {};
    var run: Run = .{ .allocator = allocator };
    errdefer run.deinit();
    const program_path = @import("../util/program_path.zig");
    var child_env = if (environ_map == null) (program_path.childEnviron(allocator) catch null) else null;
    defer if (child_env) |*map| map.deinit();
    const result = child_run.runUnheld(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ_map orelse if (child_env) |*map| map else null,
        .create_no_window = true,
    }) catch |err| {
        run.output = try std.fmt.allocPrint(allocator, "{s} did not start: {s}", .{ argv[0], @errorName(err) });
        return run;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    run.exit_code = switch (result.term) {
        .exited => |code| code,
        .unknown => |code| code,
        .signal, .stopped => null,
    };
    run.output = try tail(allocator, result.stdout, result.stderr);
    if (result.term.success() and isFile(io, expected)) {
        run.artefact = try allocator.dupe(u8, expected);
    } else {
        log.warn("{s} exited {?d}{s}{s}", .{ argv[0], run.exit_code, if (run.output.len > 0) ": " else "", run.output });
    }
    return run;
}

/// The last `max_output_tail` bytes of stdout + stderr. Caller frees.
fn tail(allocator: Allocator, stdout: []const u8, stderr: []const u8) ![]u8 {
    const joined = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ std.mem.trim(u8, stdout, " \r\n"), if (stdout.len > 0 and stderr.len > 0) "\n" else "", std.mem.trim(u8, stderr, " \r\n") });
    if (joined.len <= max_output_tail) return joined;
    defer allocator.free(joined);
    return allocator.dupe(u8, joined[joined.len - max_output_tail ..]);
}

/// `ISCC /Q /O<out> /F<Name>-setup <Name>.iss` → `<out>/<Name>-setup.exe`.
/// The output folder and name are passed explicitly (the `.iss` says the same)
/// so the artefact's path never depends on the script's defaults.
pub fn buildInstaller(allocator: Allocator, io: std.Io, tool: []const u8, script: []const u8, out_dir: []const u8, name: []const u8) !Run {
    const setup_base = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, inno.setup_suffix });
    defer allocator.free(setup_base);
    const output_flag = try std.fmt.allocPrint(allocator, "/O{s}", .{out_dir});
    defer allocator.free(output_flag);
    const file_flag = try std.fmt.allocPrint(allocator, "/F{s}", .{setup_base});
    defer allocator.free(file_flag);
    const setup_name = try std.fmt.allocPrint(allocator, "{s}.exe", .{setup_base});
    defer allocator.free(setup_name);
    const expected = try std.fs.path.join(allocator, &.{ out_dir, setup_name });
    defer allocator.free(expected);
    return runTool(allocator, io, &.{ tool, "/Q", output_flag, file_flag, script }, out_dir, null, expected);
}

/// `hdiutil create -volname <Name> -srcfolder <stage> -ov -format UDZO
/// <out>/<Name>-<version>.dmg`, over a stage holding a copy of the `.app` and
/// a link to `/Applications` (the drag-to-install gesture). The stage is
/// deleted afterwards either way.
pub fn buildDmg(allocator: Allocator, io: std.Io, tool: []const u8, app: []const u8, out_dir: []const u8, name: []const u8, version: []const u8) !Run {
    const stage = try std.fs.path.join(allocator, &.{ out_dir, dmg_stage_name });
    defer allocator.free(stage);
    try Dir.cwd().deleteTree(io, stage);
    defer Dir.cwd().deleteTree(io, stage) catch {};
    const staged_app = try std.fs.path.join(allocator, &.{ stage, std.fs.path.basename(app) });
    defer allocator.free(staged_app);
    _ = try tree.copyDir(allocator, io, app, staged_app);
    if (builtin.os.tag == .macos) {
        const link = try std.fs.path.join(allocator, &.{ stage, "Applications" });
        defer allocator.free(link);
        Dir.cwd().symLink(io, "/Applications", link, .{ .is_directory = true }) catch |err| {
            log.warn("{s}: no /Applications link in the image ({s})", .{ link, @errorName(err) });
        };
    }
    const dmg_name = try std.fmt.allocPrint(allocator, "{s}-{s}.dmg", .{ name, version });
    defer allocator.free(dmg_name);
    const dmg = try std.fs.path.join(allocator, &.{ out_dir, dmg_name });
    defer allocator.free(dmg);
    return runTool(allocator, io, &.{ tool, "create", "-volname", name, "-srcfolder", stage, "-ov", "-format", "UDZO", dmg }, out_dir, null, dmg);
}

/// `ARCH=<arch> appimagetool <out>/<Name>.AppDir <out>/<slug>-<version>-<arch>.AppImage`
/// over an AppDir built from the folder bundle: the bundle in `usr/bin/` (the
/// launcher rule finds `game/` beside the binary), `AppRun`, the `.desktop`
/// entry and a 256×256 icon at the root and in `usr/share/` — the shape
/// `make_appimage.sh` makes by hand. The AppDir is deleted after a successful
/// run and kept after a failed one, to look at.
pub fn buildAppImage(allocator: Allocator, io: std.Io, tool: []const u8, bundle_root: []const u8, out_dir: []const u8, fields: linux.RecipeFields) !Run {
    const appdir_name = try std.fmt.allocPrint(allocator, "{s}.AppDir", .{fields.name});
    defer allocator.free(appdir_name);
    const appdir = try std.fs.path.join(allocator, &.{ out_dir, appdir_name });
    defer allocator.free(appdir);
    try Dir.cwd().deleteTree(io, appdir);

    const usr_bin = try std.fs.path.join(allocator, &.{ appdir, "usr", "bin" });
    defer allocator.free(usr_bin);
    _ = try tree.copyDir(allocator, io, bundle_root, usr_bin);
    try makeExecutable(allocator, io, usr_bin, fields.launcher);

    const apprun = try linux.renderAppRun(allocator, fields);
    defer allocator.free(apprun);
    try tree.writeFileInto(allocator, io, appdir, linux.apprun_name, apprun, true);

    const desktop = try linux.renderDesktopEntry(allocator, fields);
    defer allocator.free(desktop);
    const desktop_name = try std.fmt.allocPrint(allocator, "{s}.desktop", .{fields.slug});
    defer allocator.free(desktop_name);
    try tree.writeFileInto(allocator, io, appdir, desktop_name, desktop, false);
    const applications = try std.fs.path.join(allocator, &.{ appdir, "usr", "share", "applications" });
    defer allocator.free(applications);
    try Dir.cwd().createDirPath(io, applications);
    try tree.writeFileInto(allocator, io, applications, desktop_name, desktop, false);

    const icon = try linux.appImageIcon(allocator, io, bundle_root);
    defer allocator.free(icon);
    const icon_name = try std.fmt.allocPrint(allocator, "{s}.png", .{fields.slug});
    defer allocator.free(icon_name);
    try tree.writeFileInto(allocator, io, appdir, icon_name, icon, false);
    const icons = try std.fs.path.join(allocator, &.{ appdir, "usr", "share", "icons", "hicolor", "256x256", "apps" });
    defer allocator.free(icons);
    try Dir.cwd().createDirPath(io, icons);
    try tree.writeFileInto(allocator, io, icons, icon_name, icon, false);

    const image_name = try std.fmt.allocPrint(allocator, "{s}-{s}-{s}.AppImage", .{ fields.slug, fields.version, fields.arch });
    defer allocator.free(image_name);
    const image = try std.fs.path.join(allocator, &.{ out_dir, image_name });
    defer allocator.free(image);

    // `ARCH` is how appimagetool is told the architecture; the rest of the
    // environment is this process's own (PATH, HOME, APPIMAGE_EXTRACT_AND_RUN).
    var environ = try runtimes.processEnviron().createMap(allocator);
    defer environ.deinit();
    try environ.put("ARCH", fields.arch);
    var run = try runTool(allocator, io, &.{ tool, appdir, image }, out_dir, &environ, image);
    if (run.ok()) Dir.cwd().deleteTree(io, appdir) catch {};
    return run;
}

fn makeExecutable(allocator: Allocator, io: std.Io, directory: []const u8, file_name: []const u8) !void {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return;
    const path = try std.fs.path.join(allocator, &.{ directory, file_name });
    defer allocator.free(path);
    var file = Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    try file.setPermissions(io, .executable_file);
}

// ─── The artefacts, for this platform or another ─────────────────────────────

/// A per-platform artefact `zigame build` can add beside the bundle.
pub const Artefact = enum {
    /// `--installer`: the Inno Setup script, and `<Name>-setup.exe` with ISCC.
    installer,
    /// `--mac-app`: `<Name>.app`, and a `.dmg` with hdiutil.
    mac_app,
    /// `--targz`: the Linux tarball, and an AppImage with appimagetool.
    targz,

    /// The platform the artefact runs on.
    pub fn target(self: Artefact) runtimes.Target {
        return switch (self) {
            .installer => .windows_x86_64,
            .mac_app => .macos_aarch64,
            .targz => .linux_x86_64,
        };
    }

    /// The tool that finishes it.
    pub fn tool(self: Artefact) Tool {
        return switch (self) {
            .installer => .iscc,
            .mac_app => .hdiutil,
            .targz => .appimagetool,
        };
    }

    /// The `zigame build` flag that asks for it.
    pub fn flag(self: Artefact) []const u8 {
        return switch (self) {
            .installer => "--installer",
            .mac_app => "--mac-app",
            .targz => "--targz",
        };
    }
};

/// How far one artefact got.
pub const State = enum {
    /// Written, and the tool made the finished artefact.
    finished,
    /// Written; the tool is not on this machine (`note` says where to get it).
    tool_missing,
    /// Written; the tool ran and failed (`note` has its exit code and output).
    tool_failed,
    /// Written; tools were not to be run.
    tools_off,
    /// Not written (`note` says why: no runtime for its platform, most often).
    refused,
};

/// One artefact's outcome. Every string is owned by the report's allocator.
pub const Item = struct {
    artefact: Artefact,
    target: runtimes.Target,
    /// Where the platform's runtime came from, when the bundle needed one.
    runtime: ?runtimes.Source = null,
    /// The folder bundle the artefact was made from.
    bundle_root: ?[]u8 = null,
    /// The written artefact: the `.iss`, the `.app`, the tarball.
    written: ?[]u8 = null,
    /// The script beside it for finishing by hand (`build-installer.cmd`,
    /// `make_dmg.sh`, `make_appimage.sh`).
    script: ?[]u8 = null,
    /// The tool, when it was found.
    tool_path: ?[]u8 = null,
    /// What the tool made: the Setup exe, the `.dmg`, the AppImage.
    finished: ?[]u8 = null,
    state: State = .refused,
    /// A sentence for a person ("" when there is nothing to say).
    note: []u8 = &.{},

    fn deinit(self: *Item, allocator: Allocator) void {
        inline for (.{ "bundle_root", "written", "script", "tool_path", "finished" }) |field| {
            if (@field(self, field)) |path| allocator.free(path);
        }
        allocator.free(self.note);
    }
};

/// What `buildArtefacts` did, one item per artefact asked for, in order.
pub const Report = struct {
    allocator: Allocator,
    items: []Item,

    pub fn deinit(self: *Report) void {
        for (self.items) |*item| item.deinit(self.allocator);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// What the first `bundle.build` was given: another platform's bundle is
    /// built from the same project, name and output folder.
    build: bundle.Options,
    /// The bundle already built, and the platform it is for.
    bundle_root: []const u8,
    bundle_target: ?runtimes.Target = runtimes.Target.host(),
    wanted: []const Artefact,
    /// How another platform's runtime is resolved (its `target` is replaced);
    /// null is this engine's pinned manifest, cache and network
    /// (`runtimes.ensurePinned`).
    runtime: ?runtimes.EnsureOptions = null,
    /// Where the tools are looked for (`processEnv().env` in the CLI).
    env: Env = .{},
    /// Run a tool that is found. False writes the artefacts only.
    run_tools: bool = true,
    /// The person's signing setup, or null to sign nothing: the `.app`
    /// is signed right after it is written — before `hdiutil` packs it into a
    /// `.dmg` — and the setup exe `ISCC` makes is signed once it exists.
    signer: ?*signing.Signer = null,
};

/// Write each artefact in `wanted` from a bundle for its platform — the one
/// already built when it is that platform's, else a new one around the
/// platform's runtime under `<out>/<target>/` — and run its tool when present.
/// One artefact failing never stops the next.
pub fn buildArtefacts(options: Options) !Report {
    const allocator = options.allocator;
    var items: std.ArrayList(Item) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    for (options.wanted) |artefact| {
        var item: Item = .{ .artefact = artefact, .target = artefact.target() };
        errdefer item.deinit(allocator);
        try buildOne(options, &item);
        try items.append(allocator, item);
    }
    return .{ .allocator = allocator, .items = try items.toOwnedSlice(allocator) };
}

fn buildOne(options: Options, item: *Item) !void {
    const allocator = options.allocator;
    const io = options.io;
    const target = item.target;

    // 1. A bundle for the artefact's platform.
    var other: ?bundle.Result = null;
    defer if (other) |*result| result.deinit();
    const bundle_root: []const u8 = if (options.bundle_target == target) options.bundle_root else blk: {
        var runtime = resolveRuntime(options, target) catch |err| {
            item.note = try std.fmt.allocPrint(allocator, "{s} needs a {s} zigame: {s}", .{ item.artefact.flag(), target.key(), runtimes.describe(err) });
            return;
        };
        defer runtime.deinit();
        item.runtime = runtime.source;
        var build = options.build;
        build.target = target;
        build.executable = runtime.path;
        build.single_file = false;
        build.update_url = null;
        other = bundle.build(build, null) catch |err| {
            item.note = try std.fmt.allocPrint(allocator, "the {s} bundle for {s} was not built: {s}", .{ target.key(), item.artefact.flag(), @errorName(err) });
            return;
        };
        break :blk other.?.root;
    };
    item.bundle_root = try allocator.dupe(u8, bundle_root);
    const out_dir = std.fs.path.dirname(bundle_root) orelse return error.OutputContainsProject;
    const name = std.fs.path.basename(bundle_root);

    const saved = try metadata.read(allocator, io, bundle_root);
    defer saved.deinit();
    const version = saved.value.version;

    // 2. The artefact itself, and 3. its tool.
    const tool = item.artefact.tool();
    switch (item.artefact) {
        .installer => {
            var written = inno.write(allocator, io, bundle_root, out_dir, .{ .name = name }) catch |err| return refuse(allocator, item, err);
            defer written.deinit();
            item.written = try allocator.dupe(u8, written.script_path);
            item.script = try allocator.dupe(u8, written.cmd_path);
            try finish(options, item, tool, .{ .installer = .{ .script = written.script_path, .out_dir = out_dir, .name = name } });
            if (item.state == .finished) if (options.signer) |signer| signer.signWindows(item.finished.?, name) catch |err| {
                if (err != error.SigningFailed) return err;
                item.note = try std.fmt.allocPrint(allocator, "the setup exe was not signed: {s}", .{signer.failure orelse "(no detail)"});
            };
        },
        .mac_app => {
            var written = mac_app.write(allocator, io, bundle_root, out_dir, .{ .name = name, .target = target }) catch |err| return refuse(allocator, item, err);
            defer written.deinit();
            item.written = try allocator.dupe(u8, written.path);
            item.script = try allocator.dupe(u8, written.script_path);
            if (options.signer) |signer| signer.signMacApp(written.path) catch |err| {
                if (err != error.SigningFailed) return err;
                item.state = .refused;
                item.note = try std.fmt.allocPrint(allocator, "the .app was not signed, so no .dmg was made: {s}", .{signer.failure orelse "(no detail)"});
                return;
            };
            try finish(options, item, tool, .{ .dmg = .{ .app = written.path, .out_dir = out_dir, .name = name, .version = version } });
        },
        .targz => {
            var written = linux.write(allocator, io, bundle_root, out_dir, .{ .name = name, .target = target }) catch |err| return refuse(allocator, item, err);
            defer written.deinit();
            item.written = try allocator.dupe(u8, written.archive_path);
            item.script = if (written.script_path) |path| try allocator.dupe(u8, path) else null;
            try finish(options, item, tool, .{ .appimage = .{
                .bundle_root = bundle_root,
                .out_dir = out_dir,
                .fields = .{
                    .name = name,
                    .version = version,
                    .arch = target.arch(),
                    .slug = written.slug,
                    .launcher = name,
                    .archive = std.fs.path.basename(written.archive_path),
                },
            } });
        },
    }
}

fn resolveRuntime(options: Options, target: runtimes.Target) !runtimes.Resolved {
    if (options.runtime) |template| {
        var ensure = template;
        ensure.target = target;
        return runtimes.ensure(ensure);
    }
    return runtimes.ensurePinned(options.allocator, options.io, target);
}

fn refuse(allocator: Allocator, item: *Item, err: anyerror) !void {
    item.state = .refused;
    item.note = try std.fmt.allocPrint(allocator, "{s} was not written: {s}", .{ item.artefact.flag(), @errorName(err) });
}

/// What each tool is run on.
const FinishJob = union(enum) {
    installer: struct { script: []const u8, out_dir: []const u8, name: []const u8 },
    dmg: struct { app: []const u8, out_dir: []const u8, name: []const u8, version: []const u8 },
    appimage: struct { bundle_root: []const u8, out_dir: []const u8, fields: linux.RecipeFields },
};

/// Find the tool and run it on what was just written; record how it went.
fn finish(options: Options, item: *Item, tool: Tool, job: FinishJob) !void {
    const allocator = options.allocator;
    const io = options.io;
    const found = try find(allocator, io, tool, options.env);
    if (found == null) {
        item.state = .tool_missing;
        item.note = try allocator.dupe(u8, tool.hint());
        return;
    }
    item.tool_path = found;
    if (!options.run_tools) {
        item.state = .tools_off;
        return;
    }
    var run = switch (job) {
        .installer => |args| try buildInstaller(allocator, io, found.?, args.script, args.out_dir, args.name),
        .dmg => |args| try buildDmg(allocator, io, found.?, args.app, args.out_dir, args.name, args.version),
        .appimage => |args| try buildAppImage(allocator, io, found.?, args.bundle_root, args.out_dir, args.fields),
    };
    defer run.deinit();
    if (run.artefact) |artefact| {
        item.state = .finished;
        item.finished = try allocator.dupe(u8, artefact);
        return;
    }
    item.state = .tool_failed;
    item.note = try std.fmt.allocPrint(allocator, "{s} failed (exit {?d}){s}{s}", .{ tool.displayName(), run.exit_code, if (run.output.len > 0) ": " else "", run.output });
}

// ─── Small helpers ───────────────────────────────────────────────────────────

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}
