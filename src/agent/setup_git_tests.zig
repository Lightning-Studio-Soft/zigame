//! Git for a computer without it: what is said, what is run, and that a run which ends in
//! the middle leaves nothing. No network: the installer is a stand-in.
const std = @import("std");
const builtin = @import("builtin");
const maker_install = @import("maker_install.zig");
const setup_git = @import("setup_git.zig");
const setup_trouble = @import("setup_trouble.zig");
const child_run = @import("../util/child_run.zig");
const git_process = @import("../util/git_process.zig");
const program_path = @import("../util/program_path.zig");
const stand_ins = @import("setup_stand_ins.zig");
const StandIn = stand_ins.StandIn;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

/// Patience for a stand-in, in looks of 10 ms.
const most_looks = 6000;

test "setup_git: each system's way says what happens before it does" {
    for (std.enums.values(setup_git.Way)) |way| {
        const said = setup_git.whatIsRun(way);
        try expect(said.len > 0 and said.len < 220);
    }
    try expect(std.mem.find(u8, setup_git.whatIsRun(.install), "MB from github.com") != null);
    try expect(std.mem.find(u8, setup_git.whatIsRun(.install), "No administrator") != null);
    try expect(std.mem.find(u8, setup_git.whatIsRun(.command), "your password") != null);
    try expectEqual(64, setup_git.build.sha256.len);
    try expect(std.mem.startsWith(u8, setup_git.build.url, "https://github.com/git-for-windows/git/releases/download/"));
}

test "setup_git: Windows' own line checks the download before it is put in its place" {
    var argv: [maker_install.max_argv][]const u8 = undefined;
    if (setup_git.installLine(&argv)) |line| {
        try expect(is_windows and std.mem.eql(u8, line[line.len - 1], setup_git.windows_text));
    } else try expect(!is_windows);
    // Read on every system.
    const text = setup_git.windows_text;
    // It would have to survive another program's command line.
    try expect(std.mem.findScalar(u8, text, '"') == null);
    try expect(std.mem.find(u8, text, "$sum = '" ++ setup_git.build.sha256 ++ "'") != null);
    // Each step looks at how the one before it ended.
    var after: usize = 0;
    for ([_][]const u8{
        setup_git.build.url,
        // A file that is another one ends the run there and then, with the words `setup_trouble` knows.
        ".Hash -ne $sum) { Write-Output 'Checksum verification failed'; exit 1 }",
        "tar.exe -xf $file -C $new; $code = $LASTEXITCODE",
        "if ($code -ne 0)",
        "$program, '--version'",
        "if (($run.ExitCode -ne 0) -or ($says -notlike 'git version *')) { ",
        "exit $damaged }",
        "Rename $git $old",
        "Rename $new $git",
        "exit 0",
    }) |step| {
        errdefer std.debug.print("not there, or too early: {s}\n", .{step});
        after = (std.mem.findPos(u8, text, after, step) orelse return error.NoSuchStep) + step.len;
    }
}

test "setup_git: the command to type is the one of the software manager that is there" {
    if (is_windows) return;
    var computer = try StandIn.init();
    defer computer.deinit();
    const folders = try computer.join("managers");
    try expectEqualStrings("", try setup_git.command(testing.allocator, io, folders));
    try computer.write("managers/dnf", "#!/bin/sh\n");
    try expectEqualStrings("sudo dnf install git", try setup_git.command(testing.allocator, io, folders));
}

/// Runs a stand-in for the loader to its end.
fn runToEnd(computer: *StandIn, argv: []const []const u8) !*maker_install.Install {
    try computer.tmp.dir.createDirPath(io, "temp");
    const one = try maker_install.Install.startGit(testing.allocator, io, .{
        .homes = .{ .home = computer.path, .local_app_data = try computer.join("local") },
        .argv = argv,
        .needs_free_mb = 1,
        .free_bytes = 1 << 40,
        .temp_dir = try computer.join("temp"),
    });
    errdefer one.destroy();
    for (0..most_looks) |_| {
        if (one.pump() != null) return one;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.NeverEnded;
}

test "setup_git: a run that fails takes its half away, and leaves zigame's other tools" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write("local/zigame/tools/blender/keep.txt", "keep");
    const argv = try computer.installer(
        "mkdir -p \"$home_folder/local/zigame/tools/git.new\" && echo half > \"$home_folder/local/zigame/tools/git.new/a\"; echo 'Checksum verification failed'; exit 1",
        "New-Item -ItemType Directory -Force \"$home_folder\\local\\zigame\\tools\\git.new\" | Out-Null; Set-Content \"$home_folder\\local\\zigame\\tools\\git.new\\a\" half; Write-Output 'Checksum verification failed'; exit 1",
    );
    const one = try runToEnd(&computer, argv);
    defer one.destroy();
    try expectEqual(setup_trouble.Trouble.damaged, one.ended.?.failed);
    try expect(!computer.exists("local/zigame/tools/git.new"));
    try expect(computer.exists("local/zigame/tools/blender/keep.txt"));
}

test "setup_git: one that ends well stays, and is found where zigame keeps it" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer(
        "mkdir -p \"$home_folder/local/zigame/tools/git/cmd\" && echo git > \"$home_folder/local/zigame/tools/git/cmd/git.exe\"",
        "New-Item -ItemType Directory -Force \"$home_folder\\local\\zigame\\tools\\git\\cmd\" | Out-Null; Set-Content \"$home_folder\\local\\zigame\\tools\\git\\cmd\\git.exe\" git",
    );
    const one = try runToEnd(&computer, argv);
    defer one.destroy();
    try expectEqual(maker_install.Ended.done, one.ended.?);
    try expect(computer.exists("local/zigame/tools/git/cmd/git.exe"));
    if (!is_windows) return;
    const found = (try git_process.locate(testing.allocator, io, .{ .path = "", .program_files = try computer.join("none"), .local_app_data = try computer.join("local") })) orelse return error.NotFound;
    defer testing.allocator.free(found);
    try expect(std.mem.endsWith(u8, found, "zigame\\tools\\git\\cmd\\git.exe"));
}

test "setup_git: a Git that is too old or does not start is named, with what puts it right" {
    const cases = [_]struct { said: []const u8, fault: ?setup_git.Fault }{
        .{ .said = "git version 2.50.1\n", .fault = null },
        .{ .said = "git version 2.26.0\n", .fault = null },
        .{ .said = "git version 2.39.5 (Apple Git-154)\n", .fault = null },
        .{ .said = "git version 2.56.1.windows.2\r\n", .fault = null },
        .{ .said = "git version 3.0\n", .fault = null },
        .{ .said = "git version 2.25.1\n", .fault = .{ .too_old = .{ .major = 2, .minor = 25 } } },
        .{ .said = "git version 1.8.3.1\n", .fault = .{ .too_old = .{ .major = 1, .minor = 8 } } },
        // Somebody's own build.
        .{ .said = "git version next-20261224\n", .fault = null },
        .{ .said = "", .fault = .does_not_start },
        .{ .said = "xcrun: error: invalid active developer path\n", .fault = .does_not_start },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.said});
        try testing.expectEqualDeep(case.fault, setup_git.faultOfAnswer(case.said));
    }
    var short: [setup_git.max_short]u8 = undefined;
    var buffer: [setup_git.max_words]u8 = undefined;
    const old: setup_git.Fault = .{ .too_old = .{ .major = 1, .minor = 8 } };
    try expectEqualStrings("the Git on this computer is version 1.8, too old for zigame", old.short(&short));
    for ([_]setup_git.Fault{ old, .does_not_start }) |fault| for (std.enums.values(setup_git.Way)) |way| {
        // Whole, with a way on for each system, and never the log.
        const said = fault.words(&buffer, way, false, "press Look again");
        try expect(std.mem.endsWith(u8, said, ", then press Look again.") and said.len < setup_git.max_words);
        try expect(std.mem.find(u8, said, "log") == null);
        try expect(std.mem.endsWith(u8, fault.words(&buffer, way, true, ""), "in its place."));
    };
    // Asked for real: one that answers, one that does not, one that is no program.
    var computer = try StandIn.init();
    defer computer.deinit();
    const where: git_process.Where = .{ .path = try computer.join("here"), .program_files = try computer.join("none"), .local_app_data = try computer.join("local") };
    try computer.tmp.dir.createDirPath(io, "here");
    try expect(setup_git.ask(testing.allocator, io, where) == null);
    for ([_][]const u8{ stand_ins.git_text, stand_ins.gitOf("2.17.1"), stand_ins.git_broken }, [_]?setup_git.Fault{ null, .{ .too_old = .{ .major = 2, .minor = 17 } }, .does_not_start }) |text, fault| {
        try computer.write("here/" ++ stand_ins.git_name, text);
        try testing.expectEqualDeep(fault, setup_git.ask(testing.allocator, io, where).?.fault);
        try expect(!setup_git.ask(testing.allocator, io, where).?.is_ours);
    }
    try expect(setup_git.isOurs("C:\\Users\\me\\AppData\\Local\\zigame\\tools\\git\\cmd\\git.exe"));
    try expect(!setup_git.isOurs("C:\\Program Files\\Git\\cmd\\git.exe"));
}

test "setup_git: what an earlier run left half unpacked goes with the next one that fails" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write("local/zigame/tools/git.new/a", "half");
    const one = try runToEnd(&computer, try computer.installer("exit 1", "exit 1"));
    defer one.destroy();
    try expect(one.ended.? == .failed);
    try expect(!computer.exists("local/zigame/tools/git.new"));
}

test "setup_git: a connection that drops late says that the download broke off" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, "temp");
    // 3 of about 4 MB, and then the code that the loader ends with (`maker_install.windowsLoad`).
    const code = std.fmt.comptimePrint("{d}", .{setup_trouble.Fetch.broke_off});
    const one = try maker_install.Install.startGit(testing.allocator, io, .{
        .homes = .{ .home = computer.path, .local_app_data = try computer.join("local") },
        .argv = try computer.installer(
            "head -c 3000000 /dev/zero > \"$TMPDIR/git.zip\"; while [ ! -e \"$home_folder/go\" ]; do sleep 0.05; done; exit " ++ code,
            "[IO.File]::WriteAllBytes(\"$env:TEMP\\git.zip\", (New-Object byte[] 3000000)); while (-not (Test-Path \"$home_folder\\go\")) { Start-Sleep -Milliseconds 50 }; exit " ++ code,
        ),
        .expected_mb = 4,
        .needs_free_mb = 1,
        .free_bytes = 1 << 40,
        .temp_dir = try computer.join("temp"),
    });
    defer one.destroy();
    for (0..most_looks) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 3_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    try computer.write("go", "");
    for (0..most_looks) |_| {
        if (one.pump() != null) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NeverEnded;
    try expectEqual(setup_trouble.Trouble.broke_off, one.ended.?.failed);
}

test "setup_git: the older Git is back when a run ends between the two moves, and gone after a good one" {
    const End = enum { cancelled, failed, done };
    for (std.enums.values(End)) |end| {
        errdefer std.debug.print("{s}\n", .{@tagName(end)});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.tmp.dir.createDirPath(io, "temp");
        try computer.write("local/zigame/tools/git/cmd/git.exe", "the older one");
        const one = try maker_install.Install.startGit(testing.allocator, io, .{
            .homes = .{ .home = computer.path, .local_app_data = try computer.join("local") },
            // As the script does it: the older one aside, then the new one in its place.
            .argv = try computer.installer(switch (end) {
                .cancelled => "cd \"$home_folder/local/zigame/tools\" && mv git git.zigame-old && : > \"$home_folder/holding\"; sleep 60",
                .failed => "cd \"$home_folder/local/zigame/tools\" && mv git git.zigame-old; exit 1",
                .done => "cd \"$home_folder/local/zigame/tools\" && mv git git.zigame-old && mkdir -p git/cmd && echo new > git/cmd/git.exe",
            }, switch (end) {
                .cancelled => "Set-Location \"$home_folder\\local\\zigame\\tools\"; Rename-Item git git.zigame-old; Set-Location $home_folder; Set-Content \"$home_folder\\holding\" x; Start-Sleep 60",
                .failed => "Set-Location \"$home_folder\\local\\zigame\\tools\"; Rename-Item git git.zigame-old; exit 1",
                .done => "Set-Location \"$home_folder\\local\\zigame\\tools\"; Rename-Item git git.zigame-old; New-Item -ItemType Directory git\\cmd | Out-Null; Set-Content git\\cmd\\git.exe new",
            }),
            .needs_free_mb = 1,
            .free_bytes = 1 << 40,
            .temp_dir = try computer.join("temp"),
        });
        defer one.destroy();
        for (0..most_looks) |_| {
            if (one.pump() != null) break;
            if (end == .cancelled and computer.exists("holding")) one.cancel();
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        } else return error.NeverEnded;
        try expect(!computer.exists("local/zigame/tools/git.zigame-old"));
        var buffer: [64]u8 = undefined;
        const there = try computer.tmp.dir.readFile(io, "local/zigame/tools/git/cmd/git.exe", &buffer);
        try expectEqualStrings(if (end == .done) "new" else "the older one", std.mem.trim(u8, there, "\r\n"));
    }
}

/// `git.exe`, and a `tar.exe` whose disk is full: which of the two its name says. With a
/// file `silent` beside its folder it answers nothing.
const stand_in_program =
    \\using System; using System.IO;
    \\public class Program {
    \\  public static int Main(string[] words) {
    \\    string me = System.Reflection.Assembly.GetExecutingAssembly().Location;
    \\    if (Path.GetFileName(me).ToLower() == "tar.exe") {
    \\      string half = Path.Combine(words[Array.IndexOf(words, "-C") + 1], "cmd");
    \\      Directory.CreateDirectory(half);
    \\      File.Copy(me, Path.Combine(half, "git.exe"));
    \\      Console.Error.WriteLine("mingw64/bin/git.exe: Write failed: No space left on device");
    \\      return 1;
    \\    }
    \\    if (File.Exists(Path.Combine(Path.GetDirectoryName(me), "..\\silent"))) return 1;
    \\    Console.WriteLine("git version 2.0.0.stand-in");
    \\    return 0;
    \\  }
    \\}
;

/// Makes the archives of `archives` in its own folder.
const stand_in_archives =
    \\$ErrorActionPreference = 'Stop'
    \\Set-Location $PSScriptRoot
    \\$tar = Join-Path $env:SystemRoot 'System32\tar.exe'
    \\Add-Type -Path (Join-Path $PSScriptRoot 'program.cs') -OutputAssembly (Join-Path $PSScriptRoot 'program.exe') -OutputType ConsoleApplication
    \\New-Item -ItemType Directory -Force full, whole\cmd, silent\cmd, junk\cmd | Out-Null
    \\foreach ($place in 'full\tar.exe', 'whole\cmd\git.exe', 'silent\cmd\git.exe') { Copy-Item program.exe $place }
    \\Set-Content silent\silent x
    \\Set-Content junk\cmd\git.exe 'no program'
    \\$rest = New-Object byte[] 200000
    \\(New-Object Random -ArgumentList 7).NextBytes($rest)
    \\[IO.File]::WriteAllBytes((Join-Path $PSScriptRoot 'whole\rest.bin'), $rest)
    \\foreach ($name in 'whole', 'silent', 'junk') {
    \\  & $tar -a -cf ($name + '.zip') -C $name .
    \\  if ($LASTEXITCODE -ne 0) { exit 1 }
    \\}
    \\$bytes = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'whole.zip'))
    \\$middle = [int]($bytes.Length / 2)
    \\for ($at = $middle; $at -lt $middle + 20; $at++) { $bytes[$at] = $bytes[$at] -bxor 90 }
    \\[IO.File]::WriteAllBytes((Join-Path $PSScriptRoot 'damaged.zip'), $bytes)
    \\exit 0
;

test "setup_git: only a Git that came out whole and says its version takes the older one's place" {
    if (!is_windows) return;
    const allocator = testing.allocator;
    var maker = try StandIn.init();
    defer maker.deinit();
    try maker.write("program.cs", stand_in_program);
    try maker.write("archives.ps1", stand_in_archives);
    const made = try child_run.run(allocator, io, .{ .argv = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", try maker.join("archives.ps1") } });
    defer allocator.free(made.stdout);
    defer allocator.free(made.stderr);
    if (!maker.exists("damaged.zip")) {
        std.debug.print("{s}\n{s}\n", .{ made.stdout, made.stderr });
        return error.NoArchives;
    }

    const cases = [_]struct { archive: []const u8, tar: ?[]const u8 = null, sum: ?[]const u8 = null, held: bool = false, trouble: ?setup_trouble.Trouble }{
        .{ .archive = "whole.zip", .trouble = null },
        .{ .archive = "whole.zip", .sum = "0000", .trouble = .damaged },
        .{ .archive = "damaged.zip", .trouble = .damaged },
        // The disk is full in the middle, with `cmd\git.exe` there and whole already.
        .{ .archive = "whole.zip", .tar = "full", .trouble = .no_space },
        .{ .archive = "silent.zip", .trouble = .damaged },
        .{ .archive = "junk.zip", .trouble = .damaged },
        // A program of the older one runs, or a scanner reads it.
        .{ .archive = "whole.zip", .held = true, .trouble = .in_use },
    };
    for (cases) |case| for ([_]bool{ false, true }) |older| {
        if (case.held and !older) continue;
        errdefer std.debug.print("{s}, tar {s}, over an older one: {}\n", .{ case.archive, case.tar orelse "the system's", older });
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.tmp.dir.createDirPath(io, "temp");
        if (older) {
            try computer.write("local/zigame/tools/git/cmd/git.exe", "the older one");
            try computer.write("local/zigame/tools/git/only-in-the-older-one", "x");
        }
        var held: ?std.Io.File = null;
        defer if (held) |file| file.close(io);
        if (case.held) held = try computer.tmp.dir.openFile(io, "local/zigame/tools/git/cmd/git.exe", .{});
        const arena = computer.arena.allocator();
        const head = try std.fmt.allocPrint(arena, "$env:PATH = '{s};' + $env:PATH\n$file = '{s}'\n$sum = {s}\n", .{
            if (case.tar) |folder| try maker.join(folder) else "C:\\none",
            try maker.join(case.archive),
            if (case.sum) |sum| try std.fmt.allocPrint(arena, "'{s}'", .{sum}) else "(Get-FileHash $file).Hash",
        });
        var argv: [maker_install.max_argv][]const u8 = undefined;
        var environ = try program_path.readEnviron(allocator);
        defer environ.deinit();
        try environ.put("LOCALAPPDATA", try computer.join("local"));
        const one = try maker_install.Install.startGit(allocator, io, .{
            .homes = .{ .home = computer.path, .local_app_data = try computer.join("local") },
            .argv = maker_install.powershell(&argv, try std.mem.concat(arena, u8, &.{ maker_install.windows_start, head, setup_git.windows_place })),
            .needs_free_mb = 1,
            .free_bytes = 1 << 40,
            .temp_dir = try computer.join("temp"),
            .environ = &environ,
        });
        defer one.destroy();
        for (0..most_looks) |_| {
            if (one.pump() != null) break;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        } else return error.NeverEnded;
        var said: [4096]u8 = undefined;
        errdefer std.debug.print("{s}\n", .{one.lastWords(&said)});
        if (case.trouble) |trouble| {
            try expectEqual(maker_install.Ended{ .failed = trouble }, one.ended.?);
            try expectEqual(older, computer.exists("local/zigame/tools/git"));
            if (older) {
                var buffer: [64]u8 = undefined;
                try expectEqualStrings("the older one", try computer.tmp.dir.readFile(io, "local/zigame/tools/git/cmd/git.exe", &buffer));
                try expect(computer.exists("local/zigame/tools/git/only-in-the-older-one"));
            }
        } else {
            try expectEqual(maker_install.Ended.done, one.ended.?);
            try expect(computer.exists("local/zigame/tools/git/cmd/git.exe") and computer.exists("local/zigame/tools/git/rest.bin"));
            try expect(!computer.exists("local/zigame/tools/git/only-in-the-older-one"));
        }
        try expect(!computer.exists("local/zigame/tools/git.new") and !computer.exists("local/zigame/tools/git.zigame-old"));
    };
}

test "setup_git: where zigame does not load Git itself, nothing is started and nothing is left" {
    if (is_windows) return;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, "temp");
    const one = try maker_install.Install.startGit(testing.allocator, io, .{ .homes = .{ .home = computer.path }, .free_bytes = 1 << 40, .temp_dir = try computer.join("temp") });
    defer one.destroy();
    try expectEqual(setup_trouble.Trouble.no_system, one.pump().?.failed);
    var temp = try computer.tmp.dir.openDir(io, "temp", .{ .iterate = true });
    defer temp.close(io);
    var entries = temp.iterate();
    try expect(try entries.next(io) == null);
}
