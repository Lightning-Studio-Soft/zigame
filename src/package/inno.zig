//! **Windows installer** — the rule (3): emit an Inno Setup 6 script and
//! ask for the compiler, rather than owning per-user install, upgrade-in-place,
//! Start-menu entries and the uninstall edge cases ourselves.
//!
//! ```
//! <out>/<Name>.iss           the Inno Setup script (per-user, no UAC)
//! <out>/build-installer.cmd  finds ISCC.exe and runs it, or says how to get it
//! ```
//!
//! Running it produces `<out>/<Name>-setup.exe`. This file never invokes
//! `ISCC`: Inno Setup is a separate 6 MB install many machines do not have, and
//! a build command that fails because a tool is missing is worse than one that
//! hands over a script and a one-line hint (`winget install
//! JRSoftware.InnoSetup`). `platform_tools.zig` runs it when it IS there.
//!
//! **What the script chooses, and why:**
//!   * `PrivilegesRequired=lowest` + `DefaultDirName={localappdata}\Programs\…`
//!     — a game does not need administrator rights, and asking for them raises
//!     a UAC prompt that reads like malware for an unsigned installer;
//!   * `AppId` is a **stable GUID derived from the name** (`appIdFor`), which is
//!     what makes the second installer an upgrade of the first rather than a
//!     second copy in Apps & features. It must not change between versions;
//!   * `recursesubdirs createallsubdirs` on `<bundle>\*` — the bundle is the
//!     payload, verbatim, `game/` and all;
//!   * `UninstallDisplayIcon` so Apps & features shows the game's icon rather
//!     than a blank sheet.
//!
//! Signing is deliberately absent: `SignTool` needs a certificate, which is a
//! money-and-identity problem, not code (D15 (6)).
const std = @import("std");
const name_mod = @import("name.zig");
const tree = @import("tree.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The emitted helper that runs the Inno Setup compiler.
pub const cmd_name = "build-installer.cmd";

/// The Inno Setup compiler.
pub const compiler_name = "ISCC.exe";

/// The folder under Program Files a default Inno Setup 6 install creates.
pub const compiler_dir_name = "Inno Setup 6";

/// How to get it, printed when it is not there.
pub const install_hint = "winget install JRSoftware.InnoSetup";

/// Suffix of the installer Inno Setup writes.
pub const setup_suffix = "-setup";

/// Namespace of the derived `AppId`: the standard RFC 4122 **DNS** namespace,
/// so the GUID can be recomputed by any UUIDv5 tool from the same name
/// (`uuid5(NAMESPACE_DNS, "dev.zigame.<slug>")`) rather than only by us.
pub const dns_namespace = [16]u8{
    0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1,
    0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
};

/// Reverse-DNS prefix the `AppId` is derived from (the same one the macOS
/// bundle identifier uses, so one game has one identity).
pub const app_id_prefix = "dev.zigame";

pub const Options = struct {
    /// The game's display name; put through the packaging name rule.
    name: []const u8,
    /// `AppVersion` and `VersionInfoVersion`.
    version: ?[]const u8 = null,
    /// `AppPublisher`.
    publisher: ?[]const u8 = null,
    /// File name of the launcher inside the bundle; null derives `<Name>.exe`.
    executable_name: ?[]const u8 = null,
    /// Offer a desktop shortcut (unticked by default in the wizard).
    desktop_icon: bool = true,
    /// Path the `[Files]` section reads. Null bakes in `bundle_dir` as given;
    /// `ISCC /DBundleDir=…` overrides it either way.
    bundle_path: ?[]const u8 = null,
};

/// What `write` produced. Every string is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// The emitted `<Name>.iss`.
    script_path: []u8,
    /// The emitted `build-installer.cmd`.
    cmd_path: []u8,
    /// The installer ISCC will write, if it is run.
    setup_name: []u8,
    /// The `AppId` GUID, `{XXXXXXXX-…}` — stable for this name forever.
    app_id: [38]u8,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.script_path);
        self.allocator.free(self.cmd_path);
        self.allocator.free(self.setup_name);
        self.* = undefined;
    }
};

pub const Error = error{
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
};

/// Write `<out_dir>/<Name>.iss` and `<out_dir>/build-installer.cmd` for the
/// folder bundle at `bundle_dir`. Nothing is compiled — see the file header.
pub fn write(allocator: Allocator, io: std.Io, bundle_dir: []const u8, out_dir: []const u8, options: Options) !Result {
    var name_buffer: [name_mod.max_len]u8 = undefined;
    const app_name = name_mod.sanitize(&name_buffer, options.name);
    if (app_name.len == 0) return Error.EmptyName;

    const saved = try @import("metadata.zig").read(allocator, io, bundle_dir);
    defer saved.deinit();
    const game_version = options.version orelse saved.value.version;
    const publisher = options.publisher orelse if (saved.value.author.len > 0) saved.value.author else "zigame";
    try (@import("../project/metadata_settings.zig").Settings{ .version = game_version, .author = publisher }).validate();
    const icon_path = try std.fs.path.join(allocator, &.{ bundle_dir, "icon.ico" });
    defer allocator.free(icon_path);
    const has_icon = saved.value.icon.len > 0;
    if (has_icon and !tree.exists(io, icon_path)) return error.MissingIcon;

    const executable_name = if (options.executable_name) |given|
        try allocator.dupe(u8, given)
    else
        try std.fmt.allocPrint(allocator, "{s}.exe", .{app_name});
    defer allocator.free(executable_name);

    const app_id = appIdFor(app_name);
    const raw_bundle = options.bundle_path orelse bundle_dir;
    const escaped_bundle = try escapeIsppString(allocator, raw_bundle);
    defer allocator.free(escaped_bundle);
    const script = try renderScript(allocator, .{
        .name = app_name,
        .version = game_version,
        .publisher = publisher,
        .executable = executable_name,
        .app_id = &app_id,
        .bundle_dir = escaped_bundle,
        .desktop_icon = options.desktop_icon,
        .has_icon = has_icon,
    });
    defer allocator.free(script);

    const script_name = try std.fmt.allocPrint(allocator, "{s}.iss", .{app_name});
    defer allocator.free(script_name);
    try tree.writeFileInto(allocator, io, out_dir, script_name, script, false);

    const command = try renderCommand(allocator, .{ .name = app_name, .script = script_name });
    defer allocator.free(command);
    try tree.writeFileInto(allocator, io, out_dir, cmd_name, command, false);

    const script_path = try std.fs.path.join(allocator, &.{ out_dir, script_name });
    errdefer allocator.free(script_path);
    const cmd_path = try std.fs.path.join(allocator, &.{ out_dir, cmd_name });
    errdefer allocator.free(cmd_path);
    const setup_name = try std.fmt.allocPrint(allocator, "{s}{s}.exe", .{ app_name, setup_suffix });
    errdefer allocator.free(setup_name);

    return .{
        .allocator = allocator,
        .script_path = script_path,
        .cmd_path = cmd_path,
        .setup_name = setup_name,
        .app_id = app_id,
    };
}

/// The `AppId` for a game, as `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}`:
/// a **UUID version 5** (SHA-1, name-based) of `dev.zigame.<slug>` in the DNS
/// namespace. Two properties matter and both come free from that definition —
/// the same name always gives the same GUID (so an installer upgrades its
/// predecessor instead of installing beside it), and two different names
/// practically never collide.
pub fn appIdFor(app_name: []const u8) [38]u8 {
    var slug_buffer: [name_mod.max_len]u8 = undefined;
    var identity_buffer: [app_id_prefix.len + 1 + name_mod.max_len]u8 = undefined;
    const slug = slugify(&slug_buffer, app_name);
    const identity = std.fmt.bufPrint(&identity_buffer, "{s}.{s}", .{
        app_id_prefix,
        if (slug.len > 0) slug else "game",
    }) catch identity_buffer[0..];

    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(&dns_namespace);
    hasher.update(identity);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);

    var uuid: [16]u8 = digest[0..16].*;
    // RFC 4122: four bits of version (5) and two bits of variant (RFC 4122).
    uuid[6] = (uuid[6] & 0x0f) | 0x50;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;

    var text: [38]u8 = undefined;
    _ = std.fmt.bufPrint(&text, "{{{X:0>2}{X:0>2}{X:0>2}{X:0>2}-{X:0>2}{X:0>2}-{X:0>2}{X:0>2}-{X:0>2}{X:0>2}-{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}}}", .{
        uuid[0],  uuid[1],  uuid[2],  uuid[3],
        uuid[4],  uuid[5],  uuid[6],  uuid[7],
        uuid[8],  uuid[9],  uuid[10], uuid[11],
        uuid[12], uuid[13], uuid[14], uuid[15],
    }) catch unreachable;
    return text;
}

/// A lower-case identity label: letters and digits kept, every other byte a
/// single `-`, trimmed. The result borrows `buffer`.
pub fn slugify(buffer: *[name_mod.max_len]u8, raw: []const u8) []const u8 {
    var length: usize = 0;
    var owed_separator = false;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            owed_separator = true;
            continue;
        }
        if (owed_separator) {
            owed_separator = false;
            if (length > 0 and length < buffer.len) {
                buffer[length] = '-';
                length += 1;
            }
        }
        if (length == buffer.len) break;
        buffer[length] = std.ascii.toLower(byte);
        length += 1;
    }
    return std.mem.trim(u8, buffer[0..length], "-");
}

/// Double every backslash and quote. **The trap:** Inno's preprocessor treats a
/// double-quoted string as C-like — `#define BundleDir "D:\dist\p6"` reads
/// `\d` and `\p` as escape sequences and mangles the path. Every path that
/// reaches a `#define` goes through here first. (Section lines such as
/// `Source: "{#BundleDir}\*"` are NOT preprocessor strings and must keep their
/// single backslashes, which is why this is applied to the value, not the
/// rendered file.) Caller frees.
pub fn escapeIsppString(allocator: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len + 8);
    for (text) |byte| {
        if (byte == '\\' or byte == '"') try out.append(allocator, '\\');
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

/// Everything the `.iss` needs baked in.
pub const ScriptFields = struct {
    name: []const u8,
    version: []const u8,
    publisher: []const u8,
    /// The launcher's file name inside the bundle.
    executable: []const u8,
    /// `{XXXXXXXX-…}` from `appIdFor`.
    app_id: []const u8,
    /// The folder `[Files]` reads (overridable with `ISCC /DBundleDir=…`),
    /// already through `escapeIsppString`.
    bundle_dir: []const u8,
    desktop_icon: bool,
    has_icon: bool = false,
};

/// Render `<Name>.iss`. Caller frees.
pub fn renderScript(allocator: Allocator, fields: ScriptFields) ![]u8 {
    const metadata = @import("metadata.zig");
    var version_buffer: [24]u8 = undefined;
    const native_version = metadata.windowsVersion(&version_buffer, fields.version);
    const publisher = try metadata.innoText(allocator, fields.publisher);
    defer allocator.free(publisher);
    // #emit does not scan its output for inline directives. A literal {# in
    // an author's name must not become an ISPP expression; quote as data first.
    const publisher_literal = try escapeIsppString(allocator, publisher);
    defer allocator.free(publisher_literal);
    const setup_icon = if (fields.has_icon) "SetupIconFile={#BundleDir}\\icon.ico" else "; SetupIconFile=icon.ico        ; drop an icon.ico beside this script";
    const tasks = if (fields.desktop_icon)
        \\[Tasks]
        \\Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
        \\
        \\
    else
        "";
    const desktop_icon = if (fields.desktop_icon)
        \\Name: "{userdesktop}\{#MyAppName}";     Filename: "{app}\{#MyAppExe}"; WorkingDir: "{app}"; Tasks: desktopicon
        \\
    else
        "";
    return std.fmt.allocPrint(allocator,
        \\; {[name]s} - Windows installer, Inno Setup 6. Written by `zigame build`.
        \\;
        \\; Build it (needs the free Inno Setup 6 compiler - {[hint]s}):
        \\;   {[cmd]s}
        \\;   ISCC.exe /DBundleDir="<the dist folder>" "{[name]s}.iss"
        \\;
        \\; Install and uninstall silently (what CI does):
        \\;   {[name]s}{[setup_suffix]s}.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR="<somewhere>"
        \\;   "<install dir>\unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
        \\
        \\#define MyAppName    "{[name]s}"
        \\#define MyAppVersion "{[version]s}"
        \\#define MyAppExe     "{[executable]s}"
        \\#ifndef BundleDir
        \\  #define BundleDir  "{[bundle_dir]s}"
        \\#endif
        \\
        \\[Setup]
        \\; Derived from the game's name and STABLE forever: it is what makes the next
        \\; installer an upgrade of this one instead of a second entry in Apps.
        \\AppId={{{[app_id]s}
        \\AppName={{#MyAppName}}
        \\AppVersion={{#MyAppVersion}}
        \\#emit "AppPublisher={[publisher]s}"
        \\VersionInfoVersion={[native_version]s}
        \\
        \\; --- no admin: everything lands in the user's profile --------------------
        \\PrivilegesRequired=lowest
        \\PrivilegesRequiredOverridesAllowed=dialog
        \\DefaultDirName={{localappdata}}\Programs\{{#MyAppName}}
        \\DefaultGroupName={{#MyAppName}}
        \\DisableProgramGroupPage=yes
        \\DisableDirPage=auto
        \\UninstallDisplayIcon={{app}}\{{#MyAppExe}}
        \\UninstallDisplayName={{#MyAppName}}
        \\
        \\; --- output --------------------------------------------------------------
        \\OutputDir=.
        \\OutputBaseFilename={{#MyAppName}}{[setup_suffix]s}
        \\Compression=lzma2/max
        \\SolidCompression=yes
        \\; a game bundle is 64-bit only; refuse to install on 32-bit Windows
        \\ArchitecturesAllowed=x64compatible
        \\ArchitecturesInstallIn64BitMode=x64compatible
        \\WizardStyle=modern
        \\{[setup_icon]s}
        \\; SignTool=zigame               ; wire up once a certificate exists (D15)
        \\
        \\[Languages]
        \\Name: "english"; MessagesFile: "compiler:Default.isl"
        \\
        \\{[tasks]s}[Files]
        \\; The whole bundle, verbatim: <Name>.exe + zigame-launch.json + game\**
        \\Source: "{{#BundleDir}}\*"; DestDir: "{{app}}"; Flags: ignoreversion recursesubdirs createallsubdirs
        \\
        \\[Icons]
        \\Name: "{{group}}\{{#MyAppName}}";           Filename: "{{app}}\{{#MyAppExe}}"; WorkingDir: "{{app}}"
        \\Name: "{{group}}\Uninstall {{#MyAppName}}"; Filename: "{{uninstallexe}}"
        \\{[desktop_icon]s}
        \\[Run]
        \\; only offered by the interactive wizard; /VERYSILENT skips it
        \\Filename: "{{app}}\{{#MyAppExe}}"; Description: "{{cm:LaunchProgram,{{#StringChange(MyAppName, '&', '&&')}}}}"; WorkingDir: "{{app}}"; Flags: nowait postinstall skipifsilent
        \\
        \\[UninstallDelete]
        \\; the installed copy of the project; saves live in the user's data folder,
        \\; never here, so removing this leaves nothing of the player's behind
        \\Type: filesandordirs; Name: "{{app}}\game"
        \\
    , .{
        .name = fields.name,
        .version = fields.version,
        .publisher = publisher_literal,
        .native_version = native_version,
        .setup_icon = setup_icon,
        .executable = fields.executable,
        .app_id = fields.app_id,
        .bundle_dir = fields.bundle_dir,
        .tasks = tasks,
        .desktop_icon = desktop_icon,
        .hint = install_hint,
        .cmd = cmd_name,
        .setup_suffix = setup_suffix,
    });
}

/// What `build-installer.cmd` needs baked in.
pub const CommandFields = struct {
    name: []const u8,
    /// The `.iss` beside it.
    script: []const u8,
};

/// Render `build-installer.cmd`: run `ISCC` from `PATH` or from the default
/// Inno Setup 6 folder, and print the one-line install hint when it is neither.
/// Caller frees. Written with CRLF endings — it is a batch file.
pub fn renderCommand(allocator: Allocator, fields: CommandFields) ![]u8 {
    const text = try std.fmt.allocPrint(allocator,
        \\@echo off
        \\rem {[name]s} - build the Windows installer from {[script]s}.
        \\rem Written by `zigame build`; run it from anywhere, it works in its own folder.
        \\setlocal
        \\cd /d "%~dp0"
        \\
        \\set "ISCC={[compiler]s}"
        \\where /q "%ISCC%" && goto :run
        \\set "ISCC=%ProgramFiles(x86)%\{[compiler_dir]s}\{[compiler]s}"
        \\if exist "%ISCC%" goto :run
        \\set "ISCC=%ProgramFiles%\{[compiler_dir]s}\{[compiler]s}"
        \\if exist "%ISCC%" goto :run
        \\
        \\echo {[compiler]s} was not found.
        \\echo Install the free Inno Setup 6 compiler and run this again:
        \\echo     {[hint]s}
        \\exit /b 1
        \\
        \\:run
        \\"%ISCC%" "{[script]s}"
        \\if errorlevel 1 exit /b 1
        \\echo built {[name]s}{[setup_suffix]s}.exe
        \\
    , .{
        .name = fields.name,
        .script = fields.script,
        .compiler = compiler_name,
        .compiler_dir = compiler_dir_name,
        .hint = install_hint,
        .setup_suffix = setup_suffix,
    });
    defer allocator.free(text);
    return toCrlf(allocator, text);
}

/// Rewrite bare newlines as CRLF. `cmd.exe` mis-parses a `goto` label in a
/// LF-only batch file, so the emitted `.cmd` gets Windows line endings whatever
/// machine wrote it.
fn toCrlf(allocator: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len + text.len / 16);
    for (text) |byte| {
        if (byte == '\n') try out.append(allocator, '\r');
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}
