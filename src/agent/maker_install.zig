//! **Installs an agent with its maker's own installer**: the one function behind
//! the card's Install button, `zigame agent-setup <agent> install` and the check
//! on clean machines.
//!
//! What runs is what the maker's page says to run (`curl … | bash`, `irm … | iex`),
//! with two differences nobody sees and everybody needs:
//!
//! - **The script comes whole, or it does not run.** In `curl … | bash` the shell's
//!   end is the pipe's: with no network curl fails, bash reads nothing, and the
//!   install "succeeds"; a line that breaks off leaves half a script, and half is
//!   what runs. Here it is loaded into a folder of the run's own first and started
//!   from there, and why it did not come is an exit code of its own
//!   (`setup_trouble.Fetch`).
//! - **It says how far it is.** The scripts print nothing while hundreds of megabytes
//!   load. Each writes its download to a known place, so its size there is the
//!   progress (`Place`).
//!
//! Cancel ends the script with everything it started, and takes away what this run
//! was seen writing into those places (`Install.see`). Whatever was there before it began
//! stays, and so does what another program puts there meanwhile, an install in a terminal
//! for one; the sentence names what is still there.
//!
//! Nothing here goes to the network before `start`, and `start` is a person's click.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const setup_git = @import("setup_git.zig");
const setup_offers = @import("setup_offers.zig");
const setup_trouble = @import("setup_trouble.zig");
const disk_room = @import("../util/disk_room.zig");
const program_path = @import("../util/program_path.zig");
const shared_file = @import("../util/shared_file.zig");
const rename_running = @import("../package/rename_running.zig");
const console_process = @import("console_process.zig");
const open_files = @import("open_files.zig");

const log = @import("../util/log.zig").scoped(.agent);

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Fetch = setup_trouble.Fetch;
const Trouble = setup_trouble.Trouble;
const is_windows = builtin.os.tag == .windows;

/// A maker's installer for this system.
pub const Recipe = struct {
    /// The script the maker's page names.
    script: []const u8,
    /// The command on that page, as a person may type it.
    display: []const u8,
    /// The address without the rest, for a sentence.
    host: []const u8,
    /// The shell the maker pipes it into (POSIX).
    shell: []const u8 = "bash",
    /// It writes its folder into the person's `PATH` (Windows) or shell profile. Claude
    /// Code's only says how to.
    joins_path: bool = true,
};

/// The CLI that only npm installs, and the command as a person types it.
const npm_package = "@google/gemini-cli";
pub const npm_command = "npm install -g " ++ npm_package;

/// `provider`'s installer here, or null for a CLI that only npm installs.
pub fn recipe(provider: api.Provider) ?Recipe {
    return switch (provider) {
        // Outside: https://code.claude.com/docs/en/setup, checked 2026-12-23
        .claude => if (is_windows)
            .{ .script = "https://claude.ai/install.ps1", .display = "irm https://claude.ai/install.ps1 | iex", .host = "claude.ai", .joins_path = false }
        else
            .{ .script = "https://claude.ai/install.sh", .display = "curl -fsSL https://claude.ai/install.sh | bash", .host = "claude.ai", .joins_path = false },
        // Outside: https://github.com/openai/codex#installing-and-running-codex-cli, checked 2026-12-23
        .codex => if (is_windows)
            .{ .script = "https://chatgpt.com/codex/install.ps1", .display = "irm https://chatgpt.com/codex/install.ps1 | iex", .host = "chatgpt.com" }
        else
            .{ .script = "https://chatgpt.com/codex/install.sh", .display = "curl -fsSL https://chatgpt.com/codex/install.sh | sh", .host = "chatgpt.com", .shell = "sh" },
        // Outside: https://antigravity.google/docs/getting-started, checked 2026-12-23
        .antigravity => if (is_windows)
            .{ .script = "https://antigravity.google/cli/install.ps1", .display = "irm https://antigravity.google/cli/install.ps1 | iex", .host = "antigravity.google" }
        else
            .{ .script = "https://antigravity.google/cli/install.sh", .display = "curl -fsSL https://antigravity.google/cli/install.sh | bash", .host = "antigravity.google" },
        .gemini => null,
    };
}

// ─── What is run ─────────────────────────────────────────────────────────────

/// Loads the script `$1` into the folder `$3`, then starts it with the shell `$2`, as
/// the maker's pipe does. Its own exit codes are `setup_trouble.Fetch`'s. The makers'
/// scripts load the program with curl or wget too, so without both nothing can come.
/// Some systems call wget2 wget: it ends well at an address that leads on, and has nothing.
const posix_wrapper = std.fmt.comptimePrint(
    \\file=$3/{s}
    \\command -v "$2" >/dev/null 2>&1 || exit {d}
    \\if command -v curl >/dev/null 2>&1; then
    \\  curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 30 --speed-limit 1 --speed-time 60 -o "$file" "$1"
    \\  code=$?
    \\  [ "$code" -eq 0 ] || {{ [ "$code" -lt 99 ] || code=99; exit $(({d} + code)); }}
    \\elif command -v wget >/dev/null 2>&1; then
    \\  at=$1 turn=0
    \\  until wget -q -S --max-redirect=0 --timeout=60 --tries=2 -O "$file" "$at" 2> "$3/answer"; do
    \\    next=
    \\    while read -r name value rest; do case $name in [Ll]ocation:) next=$value ;; esac; done < "$3/answer"
    \\    next=${{next%"$(printf '\r')"}}
    \\    turn=$((turn + 1))
    \\    [ "$turn" -lt 6 ] || exit {d}
    \\    case $next in https://*) at=$next ;; http://*) exit {d} ;; *) exit {d} ;; esac
    \\  done
    \\  [ -s "$file" ] || exit {d}
    \\else
    \\  exit {d}
    \\fi
    \\IFS= read -r first < "$file"
    \\case $first in '#!'*) ;; *) exit {d} ;; esac
    \\: > "$3/{s}"
    \\exec "$2" "$file"
, .{ script_name, Fetch.no_shell, Fetch.curl_base, Fetch.refused, Fetch.refused, Fetch.wget, Fetch.no_loader, Fetch.no_loader, Fetch.page, began_name });

/// What the script is called in the run's folder.
const script_name = if (is_windows) "install.ps1" else "install.sh";

/// The wrapper leaves this beside it in the moment the maker's script begins: an exit
/// code after that is the script's own, whatever its number.
const began_name = "script-began";

/// The same for PowerShell 5.1, the one every Windows has. No double quotes: they
/// would have to survive another program's command line. PowerShell reads the system's
/// proxy itself; at a company it asks for the person's own sign-in, which it is given.
/// The script is handed over as text, as the maker's `iex` does: a rule against script
/// files is no rule against that.
const windows_wrapper = windows_start ++
    "$file = Join-Path $env:TEMP '" ++ script_name ++ "'\n" ++
    windowsLoad("<script>") ++
    std.fmt.comptimePrint(
        \\$script = Get-Content -Raw -Encoding UTF8 $file
        \\if (($script -isnot [string]) -or ($script -match '^\s*<(?!#)')) {{ exit {d} }}
        \\New-Item -ItemType File -Force (Join-Path $env:TEMP '{s}') | Out-Null
        \\Invoke-Expression $script
        \\exit 0
    , .{ Fetch.page, began_name });

/// How each of zigame's own PowerShell texts begins.
pub const windows_start =
    \\$ErrorActionPreference = 'Stop'
    \\$ProgressPreference = 'SilentlyContinue'
    \\try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
    \\try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch { }
    \\try { [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials } catch { }
    \\
;

/// Loads `address` into `$file`, whole, or ends with the exit code that says why not.
/// By .NET's own hand: `Invoke-WebRequest` follows an address to one without https, and
/// 5.1's does not notice that fewer bytes came than were announced.
pub fn windowsLoad(comptime address: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        \\$at = [Uri]'{s}'
        \\try {{
        \\  for ($turn = 0; ; $turn++) {{
        \\    $ask = [Net.WebRequest]::Create($at)
        \\    $ask.AllowAutoRedirect = $false
        \\    $ask.Timeout = 60000
        \\    $ask.ReadWriteTimeout = 60000
        \\    $ask.UserAgent = 'Mozilla/5.0 (Windows NT; Windows NT 10.0) WindowsPowerShell/5.1'
        \\    $answer = $ask.GetResponse()
        \\    if ([int]$answer.StatusCode -lt 300) {{ break }}
        \\    $next = [string]$answer.Headers['Location']
        \\    $answer.Close()
        \\    $at = New-Object Uri -ArgumentList $at, $next
        \\    if (($at.Scheme -ne 'https') -or ($turn -ge 5)) {{ exit {d} }}
        \\  }}
        \\  $announced = $answer.ContentLength
        \\  $from = $answer.GetResponseStream()
        \\  $into = [IO.File]::Create($file)
        \\  try {{ $from.CopyTo($into) }} finally {{ $into.Close() }}
        \\  $answer.Close()
        \\  if (($announced -ge 0) -and ((Get-Item $file).Length -ne $announced)) {{ exit {d} }}
        \\}} catch {{
        \\  $why = $_.Exception
        \\  while (($why -isnot [Net.WebException]) -and $why.InnerException) {{ $why = $why.InnerException }}
        \\  Write-Output $why.Message
        \\  if ($why -isnot [Net.WebException]) {{
        \\    if (-2147024784, -2147024857 -contains $why.HResult) {{ exit {d} }}
        \\    if (($why -isnot [Net.Sockets.SocketException]) -and ($why -isnot [IO.IOException])) {{ exit 1 }}
        \\    if (Test-Path $file) {{ exit {d} }}
        \\    exit {d}
        \\  }}
        \\  if ($why.Response) {{ if ([int]$why.Response.StatusCode -eq 407) {{ exit {d} }} else {{ exit {d} }} }}
        \\  if ('TrustFailure', 'SecureChannelFailure' -contains [string]$why.Status) {{ exit {d} }}
        \\  if ([string]$why.Status -eq 'ProxyNameResolutionFailure') {{ exit {d} }}
        \\  if (Test-Path $file) {{ exit {d} }}
        \\  exit {d}
        \\}}
        \\
    , .{ address, Fetch.refused, Fetch.broke_off, Fetch.no_space, Fetch.broke_off, Fetch.no_answer, Fetch.proxy, Fetch.refused, Fetch.not_trusted, Fetch.proxy, Fetch.broke_off, Fetch.no_answer });
}

/// The command line that runs `text` in it.
pub fn powershell(argv: *[max_argv][]const u8, text: []const u8) []const []const u8 {
    argv[0..5].* = .{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", text };
    return argv[0..5];
}

/// Room for the wrapper with an address in it.
pub const CommandText = [windows_wrapper.len + 256]u8;

/// Longest argv `command` writes.
pub const max_argv = 7;

/// The command line for `one`, written into `argv` and `text` (the wrapper with the
/// address in it, on Windows). `folder` is the run's own, also its `TEMP`.
pub fn command(one: Recipe, folder: []const u8, argv: *[max_argv][]const u8, text: *CommandText) []const []const u8 {
    if (is_windows) {
        const size = std.mem.replacementSize(u8, windows_wrapper, "<script>", one.script);
        std.debug.assert(size <= text.len); // the addresses are `recipe`'s, far shorter than 256
        _ = std.mem.replace(u8, windows_wrapper, "<script>", one.script, text);
        return powershell(argv, text[0..size]);
    }
    argv.* = .{ "sh", "-c", posix_wrapper, "zigame", one.script, one.shell, folder };
    return argv[0..7];
}

// ─── Where a download grows, and what a run leaves ───────────────────────────

/// The folders of the person that the installers write into.
pub const Homes = struct {
    home: ?[]const u8 = null,
    /// `LOCALAPPDATA` (Windows).
    local_app_data: ?[]const u8 = null,
    /// `CODEX_HOME`, where the person has moved it.
    codex_home: ?[]const u8 = null,
    /// `CLAUDE_CONFIG_DIR`, the same for Claude Code's settings.
    claude_config: ?[]const u8 = null,

    /// The process's own.
    pub fn of(environ: *const Environ.Map) Homes {
        return .{
            .home = environ.get(if (is_windows) "USERPROFILE" else "HOME"),
            .local_app_data = environ.get("LOCALAPPDATA"),
            .codex_home = environ.get("CODEX_HOME"),
            .claude_config = environ.get("CLAUDE_CONFIG_DIR"),
        };
    }
};

/// One folder an installer writes into.
const Place = struct {
    root: enum { home, local_app_data, codex_home, scratch },
    below: []const []const u8,
    /// What its files are called at the beginning.
    prefix: []const u8,
    kind: Kind,
    /// How what this run writes here is told from what another program does.
    ours: enum {
        /// A process of the run was seen writing it (`Install.see`).
        seen,
        /// Its name ends in the number of the process that wrote it.
        numbered,
        /// Nobody but zigame writes here, and one install at a time (`Install.takeLock`).
        all,
    } = .seen,

    const Kind = enum {
        /// The download itself lies here while it comes: what is measured.
        download,
        /// What is unpacked on the way. Goes with the download.
        unpacked,
        /// Where programs end up. One that is whole stays: only a file that is still
        /// smaller than what was loaded for it goes (`isHalf`).
        program,
    };
};

/// What a run brings.
pub const What = union(enum) {
    /// This agent's program, by its maker's installer.
    agent: api.Provider,
    /// Git, on Windows (`setup_git.zig`).
    git,

    pub fn name(self: What) []const u8 {
        return switch (self) {
            .agent => |provider| setup_offers.of(provider).name,
            .git => setup_git.about.name,
        };
    }

    fn downloadMb(self: What) u64 {
        return switch (self) {
            .agent => |provider| setup_offers.of(provider).download_mb.here(),
            .git => setup_git.build.download_mb,
        };
    }

    fn needsFreeMb(self: What) u64 {
        return switch (self) {
            .agent => |provider| setup_offers.of(provider).needs_free_mb.here(),
            .git => setup_git.needs_free_mb,
        };
    }

    fn places(self: What) []const Place {
        return switch (self) {
            .agent => |provider| placesOf(provider),
            .git => &.{
                .{ .root = .scratch, .below = &.{}, .prefix = setup_git.archive_name, .kind = .download },
                // It comes to its place whole, by one move.
                .{ .root = .local_app_data, .below = &.{ "zigame", "tools" }, .prefix = setup_git.half_name, .kind = .unpacked, .ours = .all },
            },
        };
    }
};

fn placesOf(provider: api.Provider) []const Place {
    return switch (provider) {
        .claude => &.{
            .{ .root = .home, .below = &.{ ".claude", "downloads" }, .prefix = "claude-", .kind = .download },
            .{ .root = .home, .below = &.{ ".local", "share", "claude", "versions" }, .prefix = "", .kind = .program },
            .{ .root = .home, .below = &.{ ".local", "bin" }, .prefix = "claude", .kind = .program },
        },
        // Its release comes to its place whole, by one move, and the links after it.
        .codex => &.{
            // `TMPDIR` and `TEMP` point at the run's own folder.
            .{ .root = .scratch, .below = &.{}, .prefix = "", .kind = .download },
            .{ .root = .codex_home, .below = &.{ "packages", "standalone", "releases" }, .prefix = ".staging.", .kind = .unpacked, .ours = .numbered },
        },
        .antigravity => if (is_windows) &.{
            .{ .root = .local_app_data, .below = &.{ "antigravity", "staging" }, .prefix = "a", .kind = .download },
            .{ .root = .local_app_data, .below = &.{ "agy", "bin" }, .prefix = "agy", .kind = .program },
        } else &.{
            .{ .root = .home, .below = &.{ ".cache", "antigravity", "staging" }, .prefix = "agy", .kind = .download },
            // Unpacked beside the archive: no part of the download.
            .{ .root = .home, .below = &.{ ".cache", "antigravity", "staging" }, .prefix = "antigravity", .kind = .unpacked },
            .{ .root = .home, .below = &.{ ".local", "bin" }, .prefix = "agy", .kind = .program },
        },
        .gemini => &.{},
    };
}

/// Where `what` ends up and is unpacked, but for the run's own folder.
fn placePaths(arena: Allocator, what: What, homes: Homes) Allocator.Error![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (what.places()) |place| {
        if (place.root == .scratch) continue;
        try paths.append(arena, try placePath(arena, place, homes, "") orelse continue);
    }
    return paths.items;
}

fn placePath(arena: Allocator, place: Place, homes: Homes, scratch: []const u8) Allocator.Error!?[]const u8 {
    var parts: [8][]const u8 = undefined;
    var count: usize = 0;
    switch (place.root) {
        .home => parts[0] = homes.home orelse return null,
        .local_app_data => parts[0] = homes.local_app_data orelse return null,
        .scratch => parts[0] = scratch,
        .codex_home => if (homes.codex_home) |moved| {
            parts[0] = moved;
        } else {
            parts[0] = homes.home orelse return null;
            parts[1] = ".codex";
            count = 1;
        },
    }
    count += 1;
    for (place.below) |part| {
        parts[count] = part;
        count += 1;
    }
    return try std.fs.path.join(arena, parts[0..count]);
}

/// Most names of one place that are remembered from before a run. A folder with more
/// is left alone on Cancel: what is new in it can no longer be told.
const max_names = 512;

/// A place while a run goes on: its folder, and what was in it before.
const Watched = struct {
    place: Place,
    path: []const u8,
    before: []const []const u8,
    /// It had too many names to remember.
    full: bool = false,
    /// The new files that a process of this run was seen writing (`see`). The person's own
    /// install in a terminal, or another window's, may write here at the same moment.
    ours: std.ArrayList([]const u8) = .empty,

    fn isNew(self: *const Watched, name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, self.place.prefix)) return false;
        // An earlier run that was cut short left it: nobody else writes here.
        if (self.place.ours == .all) return true;
        for (self.before) |old| if (std.mem.eql(u8, old, name)) return false;
        return true;
    }

    /// Whether the run of the process `number` wrote the new `name`.
    fn isOurs(self: *const Watched, name: []const u8, number: ?u32) bool {
        switch (self.place.ours) {
            .all => return true,
            .numbered => {
                const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
                const writer = std.fmt.parseInt(u32, name[dot + 1 ..], 10) catch return false;
                return if (number) |ours| writer == ours else false;
            },
            .seen => {
                for (self.ours.items) |known| if (std.mem.eql(u8, known, name)) return true;
                return false;
            },
        }
    }
};

// ─── A run ───────────────────────────────────────────────────────────────────

/// How a run ended.
pub const Ended = union(enum) {
    /// The maker's script says it is done. Whether the program is there and starts is
    /// `setup.look`'s to say.
    done,
    failed: Trouble,
};

/// Where a run is.
pub const Progress = struct {
    /// Bytes of the download so far, and about how many it has.
    arrived: u64,
    expected: u64,
    /// The download is there and is being put in its place.
    placing: bool,
    elapsed_ms: i64,
    /// How long nothing has come.
    quiet_ms: i64,

    /// 0 to 1 for a bar, or null where nothing can be measured yet.
    pub fn fraction(self: Progress) ?f32 {
        if (self.placing) return 1;
        if (self.arrived < begun or self.expected == 0) return null;
        const part = @as(f64, @floatFromInt(self.arrived)) / @as(f64, @floatFromInt(self.expected));
        // "About": it never claims the end before the script does.
        return @floatCast(@min(part, 0.99));
    }

    /// "142 of about 330 MB".
    pub fn words(self: Progress, buffer: []u8) []const u8 {
        const megabyte = 1000 * 1000;
        // npm does not say how far it is, nor where.
        if (self.expected == 0) return "npm is installing it. That can take a minute or two.";
        if (self.placing) return "Loaded. Putting it in its place…";
        if (self.arrived < begun) return if (self.quiet_ms > slow_ms) "Nothing has come yet: this network is slow, or something holds it up." else "Starting…";
        if (self.quiet_ms > slow_ms) return std.fmt.bufPrint(buffer, "{d} of about {d} MB. Nothing has come for a while: this network is slow.", .{ self.arrived / megabyte, self.expected / megabyte }) catch "";
        return std.fmt.bufPrint(buffer, "{d} of about {d} MB", .{ self.arrived / megabyte, self.expected / megabyte }) catch "";
    }
};

/// Fewer bytes than this are the script, not yet the program.
const begun = 1000 * 1000;

/// After this long without a byte the words say so.
const slow_ms = 20_000;

/// How a run is started. Everything a test replaces is here.
pub const Options = struct {
    /// Whose folders are written to; null reads the process's environment.
    homes: ?Homes = null,
    /// What is run in place of the maker's installer (a test's stand-in).
    argv: ?[]const []const u8 = null,
    /// The maker's program that is on this computer already.
    there: ?There = null,
    /// About how large the download is, in megabytes; null is the offer's.
    expected_mb: ?u64 = null,
    /// Room it has to have; null is the offer's.
    needs_free_mb: ?u64 = null,
    /// Free room on the disk; null measures it.
    free_bytes: ?u64 = null,
    /// What measures it, for a path that may not be there yet.
    room: *const fn (Allocator, std.Io, []const u8) ?u64 = disk_room.freeFor,
    /// Where the run's own scratch folder goes; null is the system's temporary one.
    temp_dir: ?[]const u8 = null,
    /// The process environment; null is this process's own.
    environ: ?*const Environ.Map = null,
};

/// The program an install is to bring up to date or put right. Two of the installers
/// write over what they find. Antigravity CLI's leaves it alone, so that one updates
/// itself, or stands aside for a new one when it does not start.
pub const There = struct {
    path: []const u8,
    starts: bool,
};

/// How often the places are looked at.
const look_every_ms = 250;

/// What a program that stands aside is called meanwhile, after its own name.
pub const aside_suffix = ".zigame-old";

/// **One run of a maker's installer.** Made by `start`, asked every frame (or every
/// quarter second by a command) with `pump`, ended by `cancel` or by itself. One
/// thread owns it.
pub const Install = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    what: What,
    process: ?*console_process.ConsoleProcess,
    watched: []Watched,
    scratch: []const u8,
    home: []const u8,
    expected: u64,
    arrived: u64 = 0,
    placing: bool = false,
    started_ms: i64,
    looked_ms: i64 = 0,
    moved_ms: i64,
    ended: ?Ended = null,
    /// The room it has to have, in bytes, and what measures it.
    needs: u64 = 0,
    room: *const fn (Allocator, std.Io, []const u8) ?u64 = disk_room.freeFor,
    /// The folders it writes to, there or not yet, but for its own (`scratch`).
    into: []const []const u8 = &.{},
    /// Room that was left where it goes, in megabytes: when it began, or at an end for want
    /// of it. Null when that is not known, or when it would be enough again.
    free_mb: ?u64 = null,
    /// The number of its first process, and the largest thing it was seen writing on the
    /// way to a program.
    number: ?u32 = null,
    loaded: u64 = 0,
    /// Something new that a stopped run did not take away, by its whole path.
    left: []const u8 = "",
    /// Where the program was that stands aside for a new one (`There`).
    aside_for: ?[]const u8 = null,
    /// Held while it runs: two windows of zigame do not install the same thing at once.
    lock: ?std.Io.File = null,
    lock_path: []const u8 = "",
    /// It runs by zigame's own wrapper, whose exit codes are its own until the maker's
    /// script begins (`began_name`).
    wrapped: bool = true,

    /// Start `provider`'s installer. A trouble that can be seen before anything runs
    /// (no installer, no room) ends the run at once, so there is always one to draw.
    pub fn start(allocator: Allocator, io: std.Io, provider: api.Provider, options: Options) Allocator.Error!*Install {
        return begin(allocator, io, .{ .agent = provider }, options);
    }

    /// The same for Git, where zigame loads that itself (`setup_git.way`).
    pub fn startGit(allocator: Allocator, io: std.Io, options: Options) Allocator.Error!*Install {
        return begin(allocator, io, .git, options);
    }

    fn begin(allocator: Allocator, io: std.Io, what: What, options: Options) Allocator.Error!*Install {
        const self = try allocator.create(Install);
        errdefer allocator.destroy(self);
        const now = nowMs(io);
        self.* = .{
            .allocator = allocator,
            .arena = .init(allocator),
            .io = io,
            .what = what,
            .process = null,
            .watched = &.{},
            .scratch = "",
            .home = "",
            .expected = (options.expected_mb orelse what.downloadMb()) * 1000 * 1000,
            .started_ms = now,
            .moved_ms = now,
        };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();

        var own_environ: ?Environ.Map = null;
        defer if (own_environ) |*map| map.deinit();
        const environ: *const Environ.Map = options.environ orelse blk: {
            own_environ = program_path.readEnviron(allocator) catch return error.OutOfMemory;
            break :blk &own_environ.?;
        };
        const homes = options.homes orelse Homes.of(environ);
        self.home = try arena.dupe(u8, homes.home orelse {
            self.ended = .{ .failed = .no_rights };
            return self;
        });
        const one = if (what == .agent) recipe(what.agent) else null;
        // Gemini CLI comes with npm alone, which comes with Node.js.
        const npm = if (one == null and what == .agent) try program_path.findIn(arena, io, "npm", environ.get("PATH") orelse "", environ.get("PATHEXT")) else null;
        if (one == null and npm == null and what == .agent) {
            self.ended = .{ .failed = .no_node };
            return self;
        }

        self.room = options.room;
        self.needs = (options.needs_free_mb orelse what.needsFreeMb()) * 1000 * 1000;
        self.into = try placePaths(arena, what, homes);
        if (options.free_bytes orelse self.freeRoom()) |free| {
            self.free_mb = free / (1000 * 1000);
            if (free < self.needs) {
                self.ended = .{ .failed = .no_space };
                return self;
            }
        }

        const temp = options.temp_dir orelse tempDir(environ);
        if (!try self.takeLock(temp)) {
            self.ended = .{ .failed = .under_way };
            return self;
        }
        errdefer self.dropLock();
        self.scratch = try self.makeScratch(temp) orelse {
            self.dropLock();
            self.ended = .{ .failed = .no_rights };
            return self;
        };
        const leaves_it = what == .agent and what.agent == .antigravity;
        if (options.there) |there| if (leaves_it and !there.starts) try self.putAside(there.path);
        self.watched = try self.watch(homes);
        // An older Git keeps its place until the new one has said its version (`setup_git`).
        if (what == .git) if (homes.local_app_data) |folder| {
            self.aside_for = try std.fs.path.join(arena, &.{ folder, "zigame", "tools", setup_git.place_name });
        };

        var child_environ = try childEnviron(allocator, environ, self.scratch);
        defer child_environ.deinit();
        var argv: [max_argv][]const u8 = undefined;
        var text: CommandText = undefined;
        const updates_itself = leaves_it and options.there != null and options.there.?.starts;
        const line = options.argv orelse if (what == .git) setup_git.installLine(&argv) orelse {
            self.dropScratch();
            self.ended = .{ .failed = .no_system };
            return self;
        } else if (npm) |program| blk: {
            argv[0..4].* = .{ program, "install", "-g", npm_package };
            break :blk argv[0..4];
        } else if (updates_itself) blk: {
            argv[0..2].* = .{ options.there.?.path, "update" };
            break :blk argv[0..2];
        } else command(one.?, self.scratch, &argv, &text);
        self.wrapped = npm == null and !updates_itself;
        self.process = try console_process.ConsoleProcess.startWith(allocator, line, self.home, if (updates_itself) "agy update" else if (one) |maker| maker.display else if (what == .git) setup_git.build.url else npm_command, .{ .environ = &child_environ, .whole_tree = true });
        self.number = self.process.?.pid();
        log.info("installing {s} with {s}", .{ what.name(), line[0] });
        return self;
    }

    /// End it if it runs, and free it.
    pub fn destroy(self: *Install) void {
        if (self.ended == null) self.cancel();
        if (self.process) |process| process.destroy();
        const allocator = self.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// How it ended, or null while it runs. Cheap: the disk is looked at four times a
    /// second at most.
    pub fn pump(self: *Install) ?Ended {
        if (self.ended) |ended| return ended;
        const now = nowMs(self.io);
        if (now - self.looked_ms >= look_every_ms) {
            self.looked_ms = now;
            self.measure(now);
        }
        const info = self.process.?.snapshotStatus();
        switch (info.status) {
            .running => return null,
            .exited => {
                if ((info.exit_code orelse -1) == 0) self.finish() else self.fail(info.exit_code orelse -1);
            },
            .failed_to_start => {
                // Neither `sh` nor PowerShell can be started: a rule of this computer.
                self.ended = .{ .failed = .blocked };
                self.takeAway();
            },
            .stopped => {
                self.ended = .{ .failed = .cancelled };
                self.takeAway();
            },
        }
        return self.ended;
    }

    /// **Cancel**: the script ends with everything it started, and what this run put on
    /// the disk goes again.
    pub fn cancel(self: *Install) void {
        if (self.ended != null) return;
        if (self.process) |process| {
            // It may have been done a moment before the click.
            const info = process.snapshotStatus();
            if (info.status == .exited and (info.exit_code orelse -1) == 0) {
                self.finish();
                return;
            }
            // What is half written is being written now.
            self.see();
            process.stop();
        }
        self.ended = .{ .failed = .cancelled };
        self.takeAway();
    }

    /// What this run knows for the sentence about its end.
    pub fn tell(self: *const Install, about: *setup_trouble.About) void {
        about.free_mb = self.free_mb;
        about.left = self.left;
    }

    pub fn progress(self: *const Install) Progress {
        const now = nowMs(self.io);
        return .{
            .arrived = self.arrived,
            .expected = @max(self.expected, self.arrived),
            .placing = self.placing,
            .elapsed_ms = now - self.started_ms,
            .quiet_ms = now - self.moved_ms,
        };
    }

    fn finish(self: *Install) void {
        self.ended = .done;
        self.takeBack();
        self.dropScratch();
    }

    fn fail(self: *Install, exit_code: i32) void {
        var said_buffer: [4096]u8 = undefined;
        // Before anything is taken away: what is short is short now. The run's own folder may
        // be on another disk than the rest.
        const there = self.freeRoom();
        const own = self.room(self.allocator, self.io, self.scratch);
        const trouble = setup_trouble.ofFailure(.{
            .exit_code = exit_code,
            .script_began = !self.wrapped or self.hasBegun(),
            .all_ours = self.what == .git,
            .free_bytes = if (there == null) own else @min(there.?, own orelse there.?),
            .arrived = self.arrived,
            .expected = self.expected,
            .placing = self.placing,
            .said = self.lastWords(&said_buffer),
        });
        self.takeAway();
        self.ended = .{ .failed = self.orNoSpace(trouble) };
        log.warn("installing {s} failed: {s} (exit {d})", .{ self.what.name(), @tagName(self.ended.?.failed), exit_code });
    }

    /// `trouble`, or that the disk is full, by what is free now that its half is gone again. A
    /// script that could not write says "permission" on a full disk too, or nothing, and has
    /// tidied up before anybody looks. Too little room for another try is true in any case:
    /// that one would say so before it began.
    fn orNoSpace(self: *Install, trouble: Trouble) Trouble {
        switch (trouble) {
            .no_space, .no_rights, .unknown => {},
            else => return trouble,
        }
        self.free_mb = null;
        const free = self.freeRoom() orelse return trouble;
        if (free >= self.needs) return trouble;
        self.free_mb = free / (1000 * 1000);
        return .no_space;
    }

    /// The least free room among the disks it goes to; an application's data and the home
    /// folder can be two.
    fn freeRoom(self: *const Install) ?u64 {
        if (self.into.len == 0) return self.room(self.allocator, self.io, self.home);
        var least: ?u64 = null;
        for (self.into) |path| {
            const free = self.room(self.allocator, self.io, path) orelse continue;
            least = @min(least orelse free, free);
        }
        return least;
    }

    /// The end of what the installer printed, a line each, in its own words: they are for
    /// who asks.
    pub fn lastWords(self: *Install, buffer: []u8) []const u8 {
        const process = self.process orelse return "";
        var bytes: [4096]u8 = undefined;
        var spans: [console_process.max_lines]console_process.ConsoleProcess.LineSpan = undefined;
        const copy = process.copyLines(bytes[0..@min(bytes.len, buffer.len)], &spans);
        // The newest lines that fit with a break after each.
        var first = copy.spans.len;
        var room = buffer.len;
        while (first > 0 and copy.spans[first - 1].len + 1 <= room) {
            first -= 1;
            room -= copy.spans[first].len + 1;
        }
        var out: std.Io.Writer = .fixed(buffer);
        for (copy.spans[first..]) |span| out.print("{s}\n", .{bytes[span.start..][0..span.len]}) catch break; // measured above
        return std.mem.trimEnd(u8, out.buffered(), "\n");
    }

    /// Whether the maker's own script was started: before that an exit code is the
    /// loader's (`setup_trouble.Fetch`).
    fn hasBegun(self: *const Install) bool {
        const path = std.fs.path.join(self.allocator, &.{ self.scratch, began_name }) catch return false;
        defer self.allocator.free(path);
        _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return true;
    }

    // ── Looking at the disk ──

    fn watch(self: *Install, homes: Homes) Allocator.Error![]Watched {
        const arena = self.arena.allocator();
        var list: std.ArrayList(Watched) = .empty;
        for (self.what.places()) |place| {
            const path = try placePath(arena, place, homes, self.scratch) orelse continue;
            var names: std.ArrayList([]const u8) = .empty;
            var full = false;
            var dir = std.Io.Dir.openDirAbsolute(self.io, path, .{ .iterate = true }) catch {
                try list.append(arena, .{ .place = place, .path = path, .before = &.{} });
                continue;
            };
            defer dir.close(self.io);
            var entries = dir.iterate();
            while (entries.next(self.io) catch null) |entry| {
                if (names.items.len == max_names) {
                    full = true;
                    break;
                }
                try names.append(arena, try arena.dupe(u8, entry.name));
            }
            try list.append(arena, .{ .place = place, .path = path, .before = names.items, .full = full });
        }
        return list.items;
    }

    /// **Note which new files are this run's**: a process of it has them open. A download
    /// takes seconds and is looked for four times in each.
    fn see(self: *Install) void {
        const process = self.process orelse return;
        for (self.watched) |*watched| {
            if (watched.full or watched.place.root == .scratch or watched.place.ours != .seen) continue;
            var dir = std.Io.Dir.openDirAbsolute(self.io, watched.path, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var entries = dir.iterate();
            while (entries.next(self.io) catch null) |entry| {
                if (entry.kind != .file or !watched.isNew(entry.name)) continue;
                if (!watched.isOurs(entry.name, null)) {
                    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    if (!process.hasOpen(self.realPath(watched, dir, entry.name, &buffer) orelse continue)) continue;
                    const name = self.arena.allocator().dupe(u8, entry.name) catch return; // no memory: not known, so it stays
                    watched.ours.append(self.arena.allocator(), name) catch return;
                }
                if (watched.place.kind != .program) self.loaded = @max(self.loaded, sizeOf(self.io, dir, entry.name));
            }
        }
    }

    fn measure(self: *Install, now: i64) void {
        self.see();
        var most: u64 = 0;
        for (self.watched) |*watched| {
            if (watched.place.kind != .download) continue;
            most = @max(most, self.largestNew(watched));
        }
        if (most > self.arrived) {
            self.arrived = most;
            self.moved_ms = now;
            self.placing = false;
        } else if (self.arrived > 0 and most < self.arrived) {
            // What grew was moved away: it was whole.
            if (!self.placing) self.moved_ms = now;
            self.placing = true;
        } else if (self.arrived > 0 and setup_trouble.nearlyAll(self.arrived, self.expected) and now - self.moved_ms > 2 * look_every_ms) {
            self.placing = true;
        }
    }

    /// The largest new file of a place, one folder deep.
    fn largestNew(self: *Install, watched: *const Watched) u64 {
        var dir = std.Io.Dir.openDirAbsolute(self.io, watched.path, .{ .iterate = true }) catch return 0;
        defer dir.close(self.io);
        var most: u64 = 0;
        var entries = dir.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (!watched.isNew(entry.name)) continue;
            switch (entry.kind) {
                .file => most = @max(most, sizeOf(self.io, dir, entry.name)),
                .directory => {
                    var inner = dir.openDir(self.io, entry.name, .{ .iterate = true }) catch continue;
                    defer inner.close(self.io);
                    var files = inner.iterate();
                    while (files.next(self.io) catch null) |file| {
                        if (file.kind == .file) most = @max(most, sizeOf(self.io, inner, file.name));
                    }
                },
                else => {},
            }
        }
        return most;
    }

    // ── Leaving nothing behind ──

    /// What this run left half done goes: its download, what was unpacked from it, and a
    /// program that was still being written. What another program wrote stays, and so does a
    /// whole program and whatever a link leads to: an agent that worked before works after.
    fn takeAway(self: *Install) void {
        for (self.watched) |*watched| {
            if (watched.place.root == .scratch) continue;
            if (watched.full) self.left = watched.path else self.takeFrom(watched);
        }
        self.takeBack();
        self.dropScratch();
    }

    fn takeFrom(self: *Install, watched: *const Watched) void {
        var dir = std.Io.Dir.openDirAbsolute(self.io, watched.path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        // Names first: a folder is not changed while it is read.
        var names: std.ArrayList([]const u8) = .empty;
        var entries = dir.iterate();
        while (entries.next(self.io) catch null) |entry| {
            if (!watched.isNew(entry.name)) continue;
            const name = self.arena.allocator().dupe(u8, entry.name) catch break;
            names.append(self.arena.allocator(), name) catch break;
        }
        for (names.items) |name| {
            if (self.goes(watched, dir, name) and remove(self.io, dir, name)) continue;
            self.left = std.fs.path.join(self.arena.allocator(), &.{ watched.path, name }) catch watched.path;
        }
    }

    /// Whether `name` is this run's own and no use to anybody.
    fn goes(self: *const Install, watched: *const Watched, dir: std.Io.Dir, name: []const u8) bool {
        if (!watched.isOurs(name, self.number)) return false;
        if (watched.place.kind == .program and !self.isHalf(watched, dir, name)) return false;
        // Another install may write under the same name: the makers' names are one for all.
        // What was just stopped takes a moment to let go of it.
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.realPath(watched, dir, name, &buffer) orelse return false;
        for (0..5) |_| {
            if (!open_files.anywhere(self.io, path)) return true;
            std.Io.sleep(self.io, .fromMilliseconds(20), .awake) catch return false;
        }
        return false;
    }

    /// The path the system knows the file `name` by.
    fn realPath(self: *const Install, watched: *const Watched, dir: std.Io.Dir, name: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
        // Any will do on Windows, where a file cannot be asked while its writer shares nothing.
        if (is_windows) return std.fmt.bufPrint(buffer, "{s}\\{s}", .{ watched.path, name }) catch null;
        return buffer[0 .. dir.realPathFile(self.io, name, buffer) catch return null];
    }

    /// Whether the new program `name` was still being written: smaller than what was loaded
    /// for it, and nothing leads to it.
    fn isHalf(self: *const Install, watched: *const Watched, dir: std.Io.Dir, name: []const u8) bool {
        if (sizeOf(self.io, dir, name) >= self.loaded) return false;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = path_buffer[0 .. dir.realPathFile(self.io, name, &path_buffer) catch return false];
        for (self.watched) |*other| {
            if (other.place.kind != .program or other == watched) continue;
            var links = std.Io.Dir.openDirAbsolute(self.io, other.path, .{ .iterate = true }) catch continue;
            defer links.close(self.io);
            var entries = links.iterate();
            while (entries.next(self.io) catch null) |entry| {
                if (entry.kind != .sym_link or !std.mem.startsWith(u8, entry.name, other.place.prefix)) continue;
                var led_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const led = led_buffer[0 .. links.realPathFile(self.io, entry.name, &led_buffer) catch continue];
                if (std.mem.eql(u8, led, path)) return false;
            }
        }
        return true;
    }

    /// False when another window holds it. Where no lock can be had at all it goes without.
    fn takeLock(self: *Install, temp: []const u8) Allocator.Error!bool {
        const arena = self.arena.allocator();
        // By the home folder: on a computer of several people the temporary folder is shared.
        const tag = switch (self.what) {
            .agent => |provider| @tagName(provider),
            .git => "git",
        };
        const name = try std.fmt.allocPrint(arena, "zigame-installing-{s}-{x}", .{ tag, std.hash.Wyhash.hash(0, self.home) });
        const path = try std.fs.path.join(arena, &.{ temp, name });
        self.lock = shared_file.create(.cwd(), self.io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
            if (err == error.WouldBlock) return false;
            log.debug("no lock at {s}: {s}", .{ path, @errorName(err) });
            return true;
        };
        self.lock_path = path;
        return true;
    }

    fn dropLock(self: *Install) void {
        const lock = self.lock orelse return;
        self.lock = null;
        // Windows takes a file away only when it is closed; elsewhere it goes while it is held.
        if (!is_windows) std.Io.Dir.cwd().deleteFile(self.io, self.lock_path) catch {};
        lock.close(self.io);
        if (is_windows) std.Io.Dir.cwd().deleteFile(self.io, self.lock_path) catch {}; // another window has it by now
    }

    /// Out of the installer's way, in its own folder.
    fn putAside(self: *Install, path: []const u8) Allocator.Error!void {
        const arena = self.arena.allocator();
        rename_running.rename(self.allocator, self.io, path, try std.mem.concat(arena, u8, &.{ path, aside_suffix })) catch |err| {
            log.warn("{s} does not start and stays where it is: {s}", .{ path, @errorName(err) });
            return;
        };
        self.aside_for = try arena.dupe(u8, path);
    }

    /// The program that stood aside: gone once a new one is in its place, else back.
    fn takeBack(self: *Install) void {
        const path = self.aside_for orelse return;
        self.aside_for = null;
        const old = std.mem.concat(self.allocator, u8, &.{ path, aside_suffix }) catch return;
        defer self.allocator.free(old);
        // Git's script puts its old one aside itself, and only if there is one.
        std.Io.Dir.cwd().access(self.io, old, .{}) catch return;
        const has_new = if (std.Io.Dir.cwd().statFile(self.io, path, .{})) |_| true else |_| false;
        if (has_new) {
            std.Io.Dir.cwd().deleteTree(self.io, old) catch |err| log.debug("{s} stays: {s}", .{ old, @errorName(err) });
        } else rename_running.rename(self.allocator, self.io, old, path) catch |err| log.warn("{s} is called {s} now: {s}", .{ path, old, @errorName(err) });
    }

    fn makeScratch(self: *Install, temp: []const u8) Allocator.Error!?[]const u8 {
        const arena = self.arena.allocator();
        var random: [6]u8 = undefined;
        self.io.random(&random);
        const name = try std.fmt.allocPrint(arena, "zigame-install-{x}", .{&random});
        const path = try std.fs.path.join(arena, &.{ temp, name });
        std.Io.Dir.cwd().createDirPath(self.io, path) catch |err| {
            log.warn("no folder for an installer's downloads at {s}: {s}", .{ path, @errorName(err) });
            return null;
        };
        return path;
    }

    /// The run's own folder, and its lock: the last thing of a run.
    fn dropScratch(self: *Install) void {
        defer self.dropLock();
        if (self.scratch.len == 0) return;
        std.Io.Dir.cwd().deleteTree(self.io, self.scratch) catch |err| log.debug("the installer's folder {s} stays: {s}", .{ self.scratch, @errorName(err) });
    }
};

/// Takes away one entry; a link goes itself, never what it leads to. False when it stays.
fn remove(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return true;
    const gone = switch (stat.kind) {
        .directory => dir.deleteTree(io, name),
        .sym_link => dir.deleteFile(io, name) catch dir.deleteDir(io, name),
        else => dir.deleteFile(io, name),
    };
    gone catch |err| {
        log.warn("{s} of a stopped install stays: {s}", .{ name, @errorName(err) });
        return false;
    };
    return true;
}

fn sizeOf(io: std.Io, dir: std.Io.Dir, name: []const u8) u64 {
    // By its handle: a folder's own list lags behind a file that is being written.
    var file = dir.openFile(io, name, .{}) catch return 0;
    defer file.close(io);
    return (file.stat(io) catch return 0).size;
}

/// The installer's environment: its downloads go to the run's own folder, it asks
/// nothing, and on Windows the system's `tar` is the one it finds (Codex's script
/// says `tar`, and another one ahead of it on PATH reads `C:` as a computer's name).
fn childEnviron(allocator: Allocator, environ: *const Environ.Map, scratch: []const u8) Allocator.Error!Environ.Map {
    var map = try environ.clone(allocator);
    errdefer map.deinit();
    map.put(program_path.no_cwd_variable, "1") catch return error.OutOfMemory;
    map.put("CODEX_NON_INTERACTIVE", "1") catch return error.OutOfMemory;
    map.put("TMPDIR", scratch) catch return error.OutOfMemory;
    if (!is_windows) return map;
    // From PowerShell 7 it leads Windows' own PowerShell, which runs the script, to modules
    // that one cannot load; without it that one knows its own.
    _ = map.swapRemove("PSModulePath");
    map.put("TEMP", scratch) catch return error.OutOfMemory;
    map.put("TMP", scratch) catch return error.OutOfMemory;
    if (environ.get("SystemRoot")) |root| {
        const path = try std.fmt.allocPrint(allocator, "{s}\\System32;{s}", .{ root, environ.get("PATH") orelse "" });
        defer allocator.free(path);
        map.put("PATH", path) catch return error.OutOfMemory;
    }
    return map;
}

fn tempDir(environ: *const Environ.Map) []const u8 {
    if (is_windows) return environ.get("TEMP") orelse environ.get("TMP") orelse "C:\\Windows\\Temp";
    return environ.get("TMPDIR") orelse "/tmp";
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

test {
    _ = @import("maker_install_tests.zig");
}
