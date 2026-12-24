//! **Git, for a computer without it.** zigame takes back what the agent did, and keeps a
//! game's history, with Git. Windows has none, and a Mac or a Linux computer may have
//! none either. Each gets it the way its system does:
//!
//! - **Windows:** Git for Windows' own small build for programs ("MinGit"), one pinned
//!   version with its checksum, into zigame's own folder: no administrator, no question,
//!   nothing else on the computer changes, and no other program finds it there.
//! - **macOS:** Apple's window for its developer tools, which have Git in them.
//! - **Linux:** the system's own software manager, in a terminal, for it asks for the
//!   administrator's password: the card has the command to copy.
//!
//! One that is here and does not work, or is too old (`Fault`), is named, with what puts it
//! right: that is asked once it has refused something.
//!
//! The card in the chat (`editor/git_card.zig`), `zigame agent-setup git` and
//! `zigame doctor` say and do the same.
const std = @import("std");
const builtin = @import("builtin");
const maker_install = @import("maker_install.zig");
const setup_trouble = @import("setup_trouble.zig");
const child_run = @import("../util/child_run.zig");
const git_process = @import("../util/git_process.zig");
const program_path = @import("../util/program_path.zig");

const Allocator = std.mem.Allocator;

/// What is lost without it.
pub const lost = "Without Git, a free program, zigame cannot take back what the agent did and keeps no history. Everything else works.";

/// How Git comes to a system.
pub const Way = enum {
    /// zigame loads it itself.
    install,
    /// Apple's own window does.
    apple,
    /// The person types their system's command.
    command,
};

/// This system's.
pub const way: Way = switch (builtin.os.tag) {
    .windows => .install,
    .macos => .apple,
    else => .command,
};

/// One published file of Git for Windows.
pub const Build = struct {
    url: []const u8,
    sha256: []const u8,
    download_mb: u32,
};

// Outside: https://github.com/git-for-windows/git/releases/tag/v2.56.1.windows.2, checked 2026-12-23
const release = "https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/";

/// The one for this processor. A new version changes the address, the checksum and the
/// date above together; its page lists the checksums.
pub const build: Build = if (builtin.cpu.arch == .aarch64) .{
    .url = release ++ "MinGit-2.56.1.2-arm64.zip",
    .sha256 = "84ae1d8b39131a6ad363004a3681cc9fa7490ce8eb82bc4f956fa047a2701caf",
    .download_mb = 51,
} else .{
    .url = release ++ "MinGit-2.56.1.2-64-bit.zip",
    .sha256 = "e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28",
    .download_mb = 53,
};

/// The download and what is in it, both there for a moment.
pub const needs_free_mb = 300;

/// What it is called while it loads, in the run's own folder.
pub const archive_name = "git.zip";

/// Its place among zigame's own tools, and beside it where it is unpacked.
pub const place_name = "git";
pub const half_name = "git.new";

/// Whose it is, for a trouble's sentence (`setup_trouble.sentence`).
pub const about: setup_trouble.About = .{
    .name = "Git",
    .maker = "Git for Windows",
    .host = "github.com",
    .needs_mb = needs_free_mb,
    .folder = "zigame's own folder",
};

/// What Install does, before it is pressed.
pub fn whatIsRun(how: Way) []const u8 {
    return switch (how) {
        .install => std.fmt.comptimePrint("Install loads {d} MB from github.com, Git for Windows' own small build, checks it and puts it into zigame's folder. No administrator is needed.", .{build.download_mb}),
        .apple => "Git comes with Apple's developer tools. Install opens Apple's own window for them, which says how large they are.",
        .command => "Your system's software manager has it. Run this in a terminal, it asks for your password:",
    };
}

/// Whether there is a Git, as `where` says to look; null when nobody may look (a test that
/// names no folders).
pub fn isHere(allocator: Allocator, io: std.Io, where: git_process.Where) ?bool {
    if (builtin.is_test and where.path == null) return null;
    const path = (git_process.locate(allocator, io, where) catch return null) orelse return false;
    allocator.free(path);
    return true;
}

/// The oldest one that has all zigame asks of it: `git rm --pathspec-from-file`.
// Outside: https://github.com/git/git/blob/master/Documentation/RelNotes/2.26.0.adoc, checked 2026-12-24
const least = .{ .major = 2, .minor = 26 };

/// What is wrong with a Git that is here.
pub const Fault = union(enum) {
    /// It ends without its version, or not at all.
    does_not_start,
    too_old: struct { major: u32, minor: u32 },

    /// What it is, for one line. `buffer` holds it.
    pub fn short(self: Fault, buffer: *[max_short]u8) []const u8 {
        return switch (self) {
            .does_not_start => "the Git on this computer does not start",
            .too_old => |version| std.fmt.bufPrint(buffer, "the Git on this computer is version {d}.{d}, too old for zigame", .{ version.major, version.minor }) catch "the Git on this computer is too old for zigame",
        };
    }

    /// The same as a sentence, and what puts it right. One that zigame loaded is loaded
    /// again; anybody else's is left to who brought it. `again` finds the new one.
    pub fn words(self: Fault, buffer: *[max_words]u8, how: Way, is_ours: bool, again: []const u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        write(self, &writer, how, is_ours, again) catch return writer.buffered(); // cut where the buffer ends
        return writer.buffered();
    }

    fn write(self: Fault, out: *std.Io.Writer, how: Way, is_ours: bool, again: []const u8) std.Io.Writer.Error!void {
        switch (self) {
            .does_not_start => try out.writeAll("The Git on this computer does not start, so nothing can be taken back and there is no history. "),
            .too_old => |version| try out.print("The Git on this computer is version {d}.{d}. For all that zigame does with a game's history it has to be {d}.{d} or later. ", .{ version.major, version.minor, least.major, least.minor }),
        }
        if (is_ours) return out.writeAll("zigame loaded it, and loads a new one in its place.");
        try out.writeAll(switch (how) {
            .install => "Get the newest one from git-scm.com and install it over the old one, then ",
            .apple => "Get the newest one the way this one came (Apple's developer tools: Software Update in the system's settings), then ",
            .command => "Get the newest one from your system's software manager, then ",
        });
        try out.print("{s}.", .{again});
    }
};

/// The longest `Fault.short` and `Fault.words` write.
pub const max_short = 80;
pub const max_words = 400;

/// How long one may take to say its version.
const answer_seconds = 5;

/// **What is wrong with the Git at `path`**, null for nothing. It is started for this, so it
/// is asked once it has refused something, and not for each project.
pub fn faultOf(allocator: Allocator, io: std.Io, path: []const u8) ?Fault {
    const ran = child_run.run(allocator, io, .{
        .argv = &.{ path, "--version" },
        .create_no_window = true,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(answer_seconds), .clock = .awake } },
    }) catch return .does_not_start;
    defer allocator.free(ran.stdout);
    defer allocator.free(ran.stderr);
    if (ran.term != .exited or ran.term.exited != 0) return .does_not_start;
    return faultOfAnswer(ran.stdout);
}

/// `faultOf`, from what it answered: "git version 2.39.5 (Apple Git-154)".
pub fn faultOfAnswer(answer: []const u8) ?Fault {
    const begins = "git version ";
    if (!std.mem.startsWith(u8, answer, begins)) return .does_not_start;
    var numbers = std.mem.tokenizeAny(u8, answer[begins.len..], ". \r\n");
    // A name in place of a number is somebody's own build: it is let be.
    const major = std.fmt.parseInt(u32, numbers.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u32, numbers.next() orelse return null, 10) catch return null;
    if (major > least.major or (major == least.major and minor >= least.minor)) return null;
    return .{ .too_old = .{ .major = major, .minor = minor } };
}

/// Whether the Git at `path` is the one zigame loaded.
pub fn isOurs(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "\\zigame\\tools\\" ++ place_name ++ "\\cmd\\git.exe");
}

/// The Git that is here.
pub const Here = struct { fault: ?Fault, is_ours: bool };

/// The one that `where` finds, started once; null without one, or when nobody may look (a
/// test that names no folders).
pub fn ask(allocator: Allocator, io: std.Io, where: git_process.Where) ?Here {
    if (builtin.is_test and where.path == null) return null;
    const path = (git_process.locate(allocator, io, where) catch return null) orelse return null;
    defer allocator.free(path);
    return .{ .fault = faultOf(allocator, io, path), .is_ours = isOurs(path) };
}

/// Opens Apple's window; it ends at once, and the window goes on by itself.
pub const apple_command = [_][]const u8{ "/usr/bin/xcode-select", "--install" };

/// Said over Apple's own words, when its window did not open.
pub const apple_refused = "Apple's window did not open. macOS says why:";

/// **Ask for Apple's window.** Null when it is open; else what macOS said, owned by the
/// caller: that the tools are there already, most of all, and then no window comes.
pub fn askApple(allocator: Allocator, io: std.Io, argv: []const []const u8) !?[]u8 {
    const ran = try child_run.run(allocator, io, .{ .argv = argv });
    defer allocator.free(ran.stdout);
    defer allocator.free(ran.stderr);
    if (ran.term == .exited and ran.term.exited == 0) return null;
    var said = std.mem.trim(u8, ran.stderr, " \r\n");
    if (said.len == 0) said = std.mem.trim(u8, ran.stdout, " \r\n");
    // "xcode-select: note: Command line tools are already installed. …"
    for ([_][]const u8{ "xcode-select: ", "note: ", "error: " }) |begins| {
        if (std.mem.startsWith(u8, said, begins)) said = said[begins.len..];
    }
    return try allocator.dupe(u8, if (said.len == 0) "nothing" else said);
}

/// A Linux's software managers and what each is told.
const managers = [_]struct { program: []const u8, command: []const u8 }{
    .{ .program = "apt-get", .command = "sudo apt-get install git" },
    .{ .program = "dnf", .command = "sudo dnf install git" },
    .{ .program = "pacman", .command = "sudo pacman -S git" },
    .{ .program = "zypper", .command = "sudo zypper install git" },
    .{ .program = "apk", .command = "sudo apk add git" },
};

/// What a person types to get Git on this Linux; empty where none of the usual managers
/// is there (`any_manager` says so in words then). `path` is `PATH` (null: this process's).
pub fn command(allocator: Allocator, io: std.Io, path: ?[]const u8) Allocator.Error![]const u8 {
    for (managers) |manager| {
        const found = (if (path) |folders| try program_path.findIn(allocator, io, manager.program, folders, null) else try program_path.find(allocator, io, manager.program)) orelse continue;
        allocator.free(found);
        return manager.command;
    }
    return "";
}

/// Said in place of a command that is not known.
pub const any_manager = "Install the package \"git\" with your system's software manager.";

/// Loads the build, checks it, and only then puts it in its place: a run that ends in the
/// middle leaves no half of a Git. The troubles are told apart as with an agent's
/// installer, and the checksum's words are those `setup_trouble` knows.
pub const windows_text = maker_install.windows_start ++
    "$file = Join-Path $env:TEMP '" ++ archive_name ++ "'\n" ++
    "$sum = '" ++ build.sha256 ++ "'\n" ++
    maker_install.windowsLoad(build.url) ++
    windows_place;

/// Puts the archive `$file` in Git's place, once it is the one of the checksum `$sum`, came
/// out whole and **says its version there**. Until then an older Git keeps its place; in the
/// moment between the two moves it is called `git.zigame-old`, and a run that ends right
/// there is put right by `maker_install.Install.takeBack`.
///
/// `tar` says why it stopped in English on every Windows, so only one that is not there, or
/// that could not begin, is replaced by `Expand-Archive`. A program that was written a moment
/// ago is often still being looked at by a virus scanner, and its folder keeps its name
/// until that is done: hence the second tries. `Process` starts the program itself, where
/// PowerShell's own `&` hands one that cannot run to Windows' shell, and that opens a window.
pub const windows_place =
    "$tools = Join-Path $env:LOCALAPPDATA 'zigame\\tools'\n" ++
    "$new = Join-Path $tools '" ++ half_name ++ "'\n" ++
    "$git = Join-Path $tools '" ++ place_name ++ "'\n" ++
    "$old = $git + '" ++ maker_install.aside_suffix ++ "'\n" ++
    std.fmt.comptimePrint("$blocked = {d}\n$damaged = {d}\n$in_use = {d}\n", .{ setup_trouble.Fetch.blocked, setup_trouble.Fetch.damaged, setup_trouble.Fetch.in_use }) ++
    \\if ((Get-FileHash -Algorithm SHA256 $file).Hash -ne $sum) { Write-Output 'Checksum verification failed'; exit 1 }
    \\if (Test-Path $new) { Remove-Item -Recurse -Force $new }
    \\New-Item -ItemType Directory -Force $new | Out-Null
    \\$code = 1
    \\try { & tar.exe -xf $file -C $new; $code = $LASTEXITCODE } catch { Write-Output $_.Exception.Message }
    \\if ($code -ne 0) {
    \\  if (Get-ChildItem $new) { exit 1 }
    \\  Expand-Archive -Force $file $new
    \\}
    \\$program = Join-Path $new 'cmd\git.exe'
    \\try {
    \\  $ask = New-Object Diagnostics.ProcessStartInfo -ArgumentList $program, '--version'
    \\  $ask.UseShellExecute = $false
    \\  $ask.RedirectStandardOutput = $true
    \\  $run = [Diagnostics.Process]::Start($ask)
    \\  $says = $run.StandardOutput.ReadToEnd()
    \\  $run.WaitForExit()
    \\} catch {
    \\  $why = $_.Exception
    \\  while ($why.InnerException) { $why = $why.InnerException }
    \\  Write-Output $why.Message
    \\  if ((5, 225, 1260, 4551 -contains $why.NativeErrorCode) -or -not (Test-Path $program)) { exit $blocked }
    \\  exit $damaged
    \\}
    \\if (($run.ExitCode -ne 0) -or ($says -notlike 'git version *')) { Write-Output ('git --version ended with ' + $run.ExitCode); exit $damaged }
    \\function Rename($from, $to) {
    \\  for ($turn = 1; ; $turn++) {
    \\    try { [IO.Directory]::Move($from, $to); return } catch { if ($turn -ge 50) { Write-Output $_.Exception.Message; exit $in_use } }
    \\    Start-Sleep -Milliseconds 100
    \\  }
    \\}
    \\if (Test-Path $git) {
    \\  if (Test-Path $old) { Remove-Item -Recurse -Force $old }
    \\  Rename $git $old
    \\}
    \\Rename $new $git
    \\if (Test-Path $old) { try { Remove-Item -Recurse -Force $old } catch { } }
    \\exit 0
    ;

/// The command line of Install, or null where zigame does not load Git itself.
pub fn installLine(argv: *[maker_install.max_argv][]const u8) ?[]const []const u8 {
    if (way != .install) return null;
    return maker_install.powershell(argv, windows_text);
}

test {
    _ = @import("setup_git_tests.zig");
}
