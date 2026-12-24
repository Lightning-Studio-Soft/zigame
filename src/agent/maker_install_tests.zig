//! **Installing an agent**, with stand-ins for the makers' installers: how far it is is
//! seen, Cancel leaves nothing behind, a script that never came is no success, and what
//! stops it is told apart. No network and no real home.
const std = @import("std");
const builtin = @import("builtin");
const maker_install = @import("maker_install.zig");
const program_path = @import("../util/program_path.zig");
const setup = @import("setup.zig");
const setup_trouble = @import("setup_trouble.zig");
const StandIn = @import("setup_stand_ins.zig").StandIn;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const is_windows = builtin.os.tag == .windows;
const Install = maker_install.Install;

/// `pump` until it ends; a minute is far past any of these.
fn finish(one: *Install) !maker_install.Ended {
    for (0..6000) |_| {
        if (one.pump()) |ended| return ended;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.StillInstalling;
}

fn optionsFor(computer: *StandIn, argv: []const []const u8) !maker_install.Options {
    try computer.tmp.dir.createDirPath(io, "temp");
    return .{ .homes = computer.homes(), .argv = argv, .expected_mb = 4, .needs_free_mb = 1, .free_bytes = 1 << 40, .temp_dir = try computer.join("temp") };
}

/// How many entries the scratch computer's temporary folder has.
fn leftInTemp(computer: *StandIn) !usize {
    var dir = try computer.tmp.dir.openDir(io, "temp", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |_| count += 1;
    return count;
}

test "maker_install: what ends well is done, and the run's own folder is gone" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer(
        "mkdir -p \"$home_folder/.local/bin\" && echo program > \"$home_folder/.local/bin/claude\"",
        "New-Item -ItemType Directory -Force \"$home_folder\\.local\\bin\" | Out-Null; Set-Content \"$home_folder\\.local\\bin\\claude\" program",
    );
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, argv));
    defer one.destroy();
    try expectEqual(maker_install.Ended.done, try finish(one));
    try expect(computer.exists(".local/bin/claude"));
    try expectEqual(@as(usize, 0), try leftInTemp(&computer));
}

test "maker_install: the download is watched where it grows, then put in its place" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer(
        \\mkdir -p "$home_folder/.claude/downloads"
        \\head -c 3000000 /dev/zero > "$home_folder/.claude/downloads/claude-9.9.9"
        \\while [ ! -e "$home_folder/go" ]; do sleep 0.05; done
        \\rm "$home_folder/.claude/downloads/claude-9.9.9"
        \\while [ ! -e "$home_folder/end" ]; do sleep 0.05; done
    ,
        \\New-Item -ItemType Directory -Force "$home_folder\.claude\downloads" | Out-Null
        \\[IO.File]::WriteAllBytes("$home_folder\.claude\downloads\claude-9.9.9", (New-Object byte[] 3000000))
        \\while (-not (Test-Path "$home_folder\go")) { Start-Sleep -Milliseconds 50 }
        \\Remove-Item "$home_folder\.claude\downloads\claude-9.9.9"
        \\while (-not (Test-Path "$home_folder\end")) { Start-Sleep -Milliseconds 50 }
    );
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, argv));
    defer one.destroy();
    var buffer: [160]u8 = undefined;
    try testing.expectEqualStrings("Starting…", one.progress().words(&buffer));
    try expect(one.progress().fraction() == null);
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 3_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    const half_way = one.progress();
    try testing.expectEqualStrings("3 of about 4 MB", half_way.words(&buffer));
    try testing.expectApproxEqAbs(@as(f32, 0.75), half_way.fraction().?, 0.01);
    try computer.write("go", "");
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().placing) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NeverPlaced;
    try testing.expectEqualStrings("Loaded. Putting it in its place…", one.progress().words(&buffer));
    try computer.write("end", "");
    try expectEqual(maker_install.Ended.done, try finish(one));
}

test "maker_install: what is unpacked beside the download is no part of it, and Cancel takes both away" {
    if (is_windows) return error.SkipZigTest; // there the program comes as it is
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer(
        \\staging="$home_folder/.cache/antigravity/staging"
        \\mkdir -p "$staging"
        \\hold "$staging/agy.tar.gz" 3000000
        \\while [ ! -e "$home_folder/go" ]; do sleep 0.05; done
        \\hold "$staging/antigravity" 9000000
        \\echo unpacked > "$home_folder/unpacked"
        \\sleep 60
    , "exit 1");
    const one = try Install.start(testing.allocator, io, .antigravity, try optionsFor(&computer, argv));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 3_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    try computer.write("go", "");
    for (0..6000) |_| {
        if (computer.exists("unpacked")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingUnpacked;
    // Long enough for several looks at the disk.
    for (0..100) |_| {
        try expect(one.pump() == null);
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try expectEqual(@as(u64, 3_000_000), one.progress().arrived);
    try expectEqual(@as(u64, 4_000_000), one.progress().expected);
    one.cancel();
    try expect(!computer.exists(".cache/antigravity/staging/agy.tar.gz"));
    try expect(!computer.exists(".cache/antigravity/staging/antigravity"));
}

test "maker_install: Cancel ends it and takes away what it loaded, never what was there before" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write(".claude/downloads/claude-1.0.0", "the person's own");
    try computer.write(".local/bin/claude-old", "the person's own");
    const argv = try computer.installer(
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 2000000
        \\hold "$home_folder/.local/bin/claude" 5
        \\echo x > "$home_folder/holding"
        \\sleep 60
        \\echo late > "$home_folder/late"
    ,
        \\$loaded = hold "$home_folder\.claude\downloads\claude-9.9.9" 2000000
        \\$half = hold "$home_folder\.local\bin\claude" 5
        \\Set-Content "$home_folder\holding" x
        \\Start-Sleep -Seconds 60
        \\Set-Content "$home_folder\late" late
    );
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, argv));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        // The file alone is there a moment before it is held open, and is nobody's until then.
        if (computer.exists("holding")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    one.cancel();
    try expectEqual(maker_install.Ended{ .failed = .cancelled }, one.pump() orelse return error.StillInstalling);
    try expect(!computer.exists(".claude/downloads/claude-9.9.9"));
    try expect(!computer.exists(".local/bin/claude"));
    try expect(computer.exists(".claude/downloads/claude-1.0.0"));
    try expect(computer.exists(".local/bin/claude-old"));
    try testing.expectEqualStrings("", one.left);
    try expectEqual(@as(usize, 0), try leftInTemp(&computer));
}

test "maker_install: too little room is said before anything is loaded" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer("echo ran > \"$home_folder/ran\"", "Set-Content \"$home_folder\\ran\" ran");
    var options = try optionsFor(&computer, argv);
    options.free_bytes = 100;
    const one = try Install.start(testing.allocator, io, .claude, options);
    defer one.destroy();
    try expectEqual(maker_install.Ended{ .failed = .no_space }, one.pump() orelse return error.ItRuns);
    try expect(!computer.exists("ran"));
}

/// Two disks: what lies below `small` is on the one with `on_small` bytes free, everything
/// else on one with plenty.
const TwoDisks = struct {
    var small: []const u8 = "";
    var on_small: u64 = 0;
    const plenty = 200 * 1000 * 1000 * 1000;

    fn room(_: std.mem.Allocator, _: std.Io, path: []const u8) ?u64 {
        return if (std.mem.startsWith(u8, path, small)) on_small else plenty;
    }
};

test "maker_install: the room that counts is the one of the disk it goes to" {
    var computer = try StandIn.init();
    defer computer.deinit();
    var options = try optionsFor(&computer, try computer.installer("echo ran > \"$home_folder/ran\"", "Set-Content \"$home_folder\\ran\" ran"));
    options.free_bytes = null;
    options.room = TwoDisks.room;
    options.needs_free_mb = null;
    // Git goes below the local application data, and the home folder is on another disk.
    options.homes.?.local_app_data = try computer.join("local");
    TwoDisks.small = options.homes.?.local_app_data.?;
    TwoDisks.on_small = 90 * 1000 * 1000;
    {
        const one = try Install.startGit(testing.allocator, io, options);
        defer one.destroy();
        try expectEqual(maker_install.Ended{ .failed = .no_space }, one.pump() orelse return error.ItRuns);
        try expect(!computer.exists("ran"));
        var about = @import("setup_git.zig").about;
        one.tell(&about);
        try expectEqual(@as(?u64, 90), about.free_mb);
    }
    // An agent goes to the home folder, whatever else is full.
    const agent = try Install.start(testing.allocator, io, .claude, options);
    defer agent.destroy();
    try expectEqual(maker_install.Ended.done, try finish(agent));
}

test "maker_install: a disk that filled up is named, whatever the script made of it" {
    const Case = struct { small: []const u8, left: u64, script: []const u8, ended: setup_trouble.Trouble, free_mb: ?u64 };
    for ([_]Case{
        // The temporary folder's own disk, full to the end: the download did not fit.
        .{ .small = "temp", .left = 3, .script = "exit 1", .ended = .no_space, .free_mb = null },
        // Antigravity's says "permission" of every program it could not write, and has tidied up
        // before it ends. Another try would find too little room.
        .{ .small = "", .left = 400, .script = "echo 'Write Error: Permission denied when attempting to write the binary'; exit 1", .ended = .no_space, .free_mb = 400 },
        .{ .small = "", .left = 400, .script = "echo 'Extraction Error: Failed to extract binary from archive'; exit 1", .ended = .no_space, .free_mb = 400 },
        // With room for another try it is what it says.
        .{ .small = "", .left = 4000, .script = "echo 'Write Error: Permission denied when attempting to write the binary'; exit 1", .ended = .no_rights, .free_mb = null },
        // It was full for a moment, and there is room again: no number that would look like enough.
        .{ .small = "", .left = 4000, .script = "echo 'cp: error writing: No space left on device'; exit 1", .ended = .no_space, .free_mb = null },
    }) |case| {
        errdefer std.debug.print("{d} MB left, {s}\n", .{ case.left, case.script });
        var computer = try StandIn.init();
        defer computer.deinit();
        var options = try optionsFor(&computer, try computer.installer(case.script, case.script));
        options.free_bytes = null;
        options.needs_free_mb = 1000;
        options.room = TwoDisks.room;
        TwoDisks.small = try computer.join(case.small);
        TwoDisks.on_small = TwoDisks.plenty;
        const one = try Install.start(testing.allocator, io, .antigravity, options);
        defer one.destroy();
        TwoDisks.on_small = case.left * 1000 * 1000;
        try expectEqual(maker_install.Ended{ .failed = case.ended }, try finish(one));
        var about = setup.aboutOffer(.antigravity);
        one.tell(&about);
        try expectEqual(case.free_mb, about.free_mb);
    }
}

test "maker_install: Gemini CLI has no installer of its maker's, so it needs Node.js" {
    var computer = try StandIn.init();
    defer computer.deinit();
    // A computer whose PATH leads nowhere: no npm.
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var options = try optionsFor(&computer, &.{});
    options.argv = null;
    options.environ = &environ;
    const one = try Install.start(testing.allocator, io, .gemini, options);
    defer one.destroy();
    try expectEqual(maker_install.Ended{ .failed = .no_node }, one.pump() orelse return error.ItRuns);
}

test "maker_install: what the installer says at its end names the trouble" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const argv = try computer.installer("echo 'Checksum verification failed'; exit 1", "Write-Output 'Checksum verification failed'; exit 1");
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, argv));
    defer one.destroy();
    try expectEqual(maker_install.Ended{ .failed = .damaged }, try finish(one));
}

test "maker_install: an Antigravity CLI that does not start stands aside for a new one, and comes back when none came" {
    // Its installer leaves alone what it finds: over a broken one it did nothing, and said it was done.
    for ([_]bool{ true, false }) |comes| {
        errdefer std.debug.print("a new one comes: {}\n", .{comes});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.write(".local/bin/agy", "broken");
        const argv = if (comes) try computer.installer(
            \\[ -e "$home_folder/.local/bin/agy" ] && exit 0
            \\echo new > "$home_folder/.local/bin/agy"
        ,
            \\if (Test-Path "$home_folder\.local\bin\agy") { exit 0 }
            \\Set-Content "$home_folder\.local\bin\agy" new
        ) else try computer.installer("exit 1", "exit 1");
        var options = try optionsFor(&computer, argv);
        options.there = .{ .path = try computer.join(".local/bin/agy"), .starts = false };
        const one = try Install.start(testing.allocator, io, .antigravity, options);
        defer one.destroy();
        const ended = try finish(one);
        try expectEqual(comes, ended == .done);
        var buffer: [16]u8 = undefined;
        const text = try computer.tmp.dir.readFile(io, ".local/bin/agy", &buffer);
        try testing.expectEqualStrings(if (comes) "new" else "broken", std.mem.trim(u8, text, "\r\n"));
        try expect(!computer.exists(".local/bin/agy.zigame-old"));
    }
}

// ─── The makers' own command, against a stand-in for the network ────────────

/// Run `recipe`'s real command with only `tools` on the `PATH`: stand-ins for curl and
/// wget, and links to the shells it needs.
fn runRecipe(computer: *StandIn, shells: []const []const u8) !maker_install.Ended {
    for (shells) |shell| {
        const real = try program_path.find(testing.allocator, io, shell) orelse return error.SkipZigTest;
        defer testing.allocator.free(real);
        var buffer: [64]u8 = undefined;
        try computer.tmp.dir.symLink(io, real, try std.fmt.bufPrint(&buffer, "bin/{s}", .{shell}), .{});
    }
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", computer.bin);
    try environ.put("HOME", computer.path);
    var options = try optionsFor(computer, &.{});
    options.argv = null;
    options.environ = &environ;
    const one = try Install.start(testing.allocator, io, .claude, options);
    defer one.destroy();
    return finish(one);
}

/// A `curl` (or `wget`) that writes `text` where it is told to and ends with `code`. Without a
/// text there is no file either.
fn loader(computer: *StandIn, name: []const u8, flag: []const u8, text: []const u8, code: u8) !void {
    const script = try std.fmt.allocPrint(computer.arena.allocator(),
        \\#!/bin/sh
        \\while [ $# -gt 0 ]; do
        \\  if [ "$1" = {s} ]; then file=$2; fi
        \\  shift
        \\done
        \\[ -z '{s}' ] || printf '%s\n' '{s}' > "$file"
        \\exit {d}
        \\
    , .{ flag, text, text, code });
    var buffer: [64]u8 = undefined;
    try computer.write(try std.fmt.bufPrint(&buffer, "bin/{s}", .{name}), script);
}

const good_script = "#!/bin/bash\necho hello > \"$HOME/installed\"";

test "maker_install: the script is loaded whole and then run; half of one never runs" {
    if (is_windows) return error.SkipZigTest;
    const cases = [_]struct { name: []const u8, flag: []const u8, text: []const u8, code: u8, ended: maker_install.Ended, runs: bool }{
        .{ .name = "curl", .flag = "-o", .text = good_script, .code = 0, .ended = .done, .runs = true },
        // Ubuntu's desktop comes with wget alone.
        .{ .name = "wget", .flag = "-O", .text = good_script, .code = 0, .ended = .done, .runs = true },
        // "transfer closed with outstanding read data remaining": the half that came must not run.
        .{ .name = "curl", .flag = "-o", .text = good_script, .code = 18, .ended = .{ .failed = .broke_off }, .runs = false },
        // In `curl … | bash` this one ended well.
        .{ .name = "curl", .flag = "-o", .text = "", .code = 6, .ended = .{ .failed = .no_network }, .runs = false },
        .{ .name = "curl", .flag = "-o", .text = "", .code = 22, .ended = .{ .failed = .refused }, .runs = false },
        .{ .name = "wget", .flag = "-O", .text = "", .code = 4, .ended = .{ .failed = .no_network }, .runs = false },
        // Fedora's is wget2, which ends well at an address that leads on, without a file.
        .{ .name = "wget", .flag = "-O", .text = "", .code = 0, .ended = .{ .failed = .no_loader }, .runs = false },
        // A sign-in page of the network's, or a "not in your country".
        .{ .name = "curl", .flag = "-o", .text = "<!DOCTYPE html><title>Sign in to this network</title>", .code = 0, .ended = .{ .failed = .refused }, .runs = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}: {s} ends with {d}\n", .{ index, case.name, case.code });
        var computer = try StandIn.init();
        defer computer.deinit();
        try loader(&computer, case.name, case.flag, case.text, case.code);
        try expectEqual(case.ended, try runRecipe(&computer, &.{ "sh", "bash" }));
        try expectEqual(case.runs, computer.exists("installed"));
        try expectEqual(@as(usize, 0), try leftInTemp(&computer));
    }
}

test "maker_install: without curl and wget nothing can be loaded, and that is what is said" {
    if (is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try expectEqual(maker_install.Ended{ .failed = .no_loader }, try runRecipe(&computer, &.{ "sh", "bash" }));
}

test "maker_install: Windows says that nobody answered, in whatever language it speaks" {
    if (!is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, "temp");
    var argv: [maker_install.max_argv][]const u8 = undefined;
    var text: maker_install.CommandText = undefined;
    // This very computer, on a port nothing listens on: no network is asked.
    const line = maker_install.command(.{ .script = "http://127.0.0.1:9/install.ps1", .display = "", .host = "" }, try computer.join("temp"), &argv, &text);
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, line));
    defer one.destroy();
    try expectEqual(maker_install.Ended{ .failed = .no_network }, try finish(one));
}

test "maker_install: the installer finds Windows' own tar before any other" {
    if (!is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write("bin/tar.cmd", "@exit /b 1\r\n");
    var environ = try program_path.readEnviron(testing.allocator);
    defer environ.deinit();
    const old = environ.get("PATH") orelse "";
    const path = try std.mem.concat(computer.arena.allocator(), u8, &.{ computer.bin, ";", old });
    try environ.put("PATH", path);
    const argv = try computer.installer("", "Set-Content \"$home_folder\\which\" (Get-Command tar).Source");
    var options = try optionsFor(&computer, argv);
    options.environ = &environ;
    const one = try Install.start(testing.allocator, io, .codex, options);
    defer one.destroy();
    try expectEqual(maker_install.Ended.done, try finish(one));
    var buffer: [512]u8 = undefined;
    const which = try computer.tmp.dir.readFile(io, "which", &buffer);
    try expect(std.ascii.findIgnoreCase(which, "System32\\tar.exe") != null);
}

// ─── Beside the straight way ─────────────────────────────────────────────────

test "maker_install: how the maker's own script ends is not taken for the network" {
    for ([_]i32{ 101, 126, 127, 130, 132, 134, 139, 143, 199 }) |code| {
        errdefer std.debug.print("exit code {d}\n", .{code});
        const said = setup_trouble.ofFailure(.{ .exit_code = code, .script_began = true, .arrived = 330_000_000, .expected = 330_000_000 });
        try expect(said != .no_network and said != .broke_off and said != .refused);
    }
}

test "maker_install: a program that this processor cannot run, and a system without bash, are named" {
    if (is_windows) return error.SkipZigTest;
    for ([_]struct { script: []const u8, shells: []const []const u8, trouble: setup_trouble.Trouble }{
        .{ .script = "#!/bin/bash\nexit 132", .shells = &.{ "sh", "bash" }, .trouble = .no_system },
        // The very number curl's "no such host" has here, from the maker's own script.
        .{ .script = "#!/bin/bash\nexit 106", .shells = &.{ "sh", "bash" }, .trouble = .unknown },
        .{ .script = good_script, .shells = &.{"sh"}, .trouble = .no_shell },
    }) |case| {
        errdefer std.debug.print("{s} was expected\n", .{@tagName(case.trouble)});
        var computer = try StandIn.init();
        defer computer.deinit();
        try loader(&computer, "curl", "-o", case.script, 0);
        try expectEqual(maker_install.Ended{ .failed = case.trouble }, try runRecipe(&computer, case.shells));
        try expect(!computer.exists("installed"));
    }
}

test "maker_install: with wget alone the way to the script is followed over https and no other way" {
    if (is_windows) return error.SkipZigTest;
    for ([_]struct { next: []const u8, ended: maker_install.Ended }{
        .{ .next = "https://example.com/install.sh", .ended = .done },
        .{ .next = "http://example.com/install.sh", .ended = .{ .failed = .refused } },
    }) |case| {
        errdefer std.debug.print("sent on to {s}\n", .{case.next});
        var computer = try StandIn.init();
        defer computer.deinit();
        // As the real one with `-S --max-redirect=0`: it prints the answer and ends with 8.
        try computer.write("bin/wget", try std.fmt.allocPrint(computer.arena.allocator(),
            \\#!/bin/sh
            \\while [ $# -gt 0 ]; do
            \\  if [ "$1" = -O ]; then file=$2; fi
            \\  at=$1
            \\  shift
            \\done
            \\if [ "$at" != '{s}' ]; then printf '  HTTP/1.1 302 Found\r\n  Location: {s}\r\n' >&2; exit 8; fi
            \\printf '%s\n' '{s}' > "$file"
            \\
        , .{ case.next, case.next, good_script }));
        try expectEqual(case.ended, try runRecipe(&computer, &.{ "sh", "bash" }));
        try expectEqual(case.ended == .done, computer.exists("installed"));
    }
}

test "maker_install: two at once are one, and the next one can start when it has ended" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const options = try optionsFor(&computer, try computer.installer("sleep 60", "Start-Sleep 60"));
    const first = try Install.start(testing.allocator, io, .claude, options);
    {
        defer first.destroy();
        const second = try Install.start(testing.allocator, io, .claude, options);
        defer second.destroy();
        try expectEqual(maker_install.Ended{ .failed = .under_way }, second.pump() orelse return error.BothAtOnce);
        // Another agent's is another matter.
        const other = try Install.start(testing.allocator, io, .codex, options);
        defer other.destroy();
        try expect(other.pump() == null);
        try expect(first.pump() == null);
    }
    const third = try Install.start(testing.allocator, io, .claude, options);
    defer third.destroy();
    try expect(third.pump() == null);
}

test "maker_install: the installer's own words keep their lines" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, try computer.installer("echo one; echo two; exit 1", "Write-Output one two; exit 1")));
    defer one.destroy();
    _ = try finish(one);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("one\ntwo", one.lastWords(&buffer));
    // The newest, where not all of it fits.
    try testing.expectEqualStrings("two", one.lastWords(buffer[0..5]));
}

test "maker_install: what npm does is not called loaded before anything is there" {
    var buffer: [160]u8 = undefined;
    const at_npm: maker_install.Progress = .{ .arrived = 0, .expected = 0, .placing = false, .elapsed_ms = 500, .quiet_ms = 500 };
    try expect(std.mem.startsWith(u8, at_npm.words(&buffer), "npm is installing it"));
    // An address that takes the call and then says nothing is told after a while.
    var held: maker_install.Progress = .{ .arrived = 0, .expected = 330_000_000, .placing = false, .elapsed_ms = 500, .quiet_ms = 500 };
    try testing.expectEqualStrings("Starting…", held.words(&buffer));
    held.quiet_ms = 30_000;
    try expect(std.mem.find(u8, held.words(&buffer), "Nothing has come yet") != null);
}

test "maker_install: Cancel of an update leaves an agent that can be started" {
    if (is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write(".local/share/claude/versions/2.0.0", "#!/bin/sh\necho 2.0.0\n");
    try computer.tmp.dir.createDirPath(io, ".local/bin");
    try computer.tmp.dir.symLink(io, try computer.join(".local/share/claude/versions/2.0.0"), ".local/bin/claude", .{});
    // Smaller than what was loaded, as a program that was packed: that a link leads to it counts.
    const argv = try computer.installer(
        \\mkdir -p "$home_folder/.claude/downloads"
        \\hold "$home_folder/.claude/downloads/claude-3.0.0" 2000000
        \\hold "$home_folder/.local/share/claude/versions/3.0.0" 5
        \\ln -sfn "$home_folder/.local/share/claude/versions/3.0.0" "$home_folder/.local/bin/claude"
        \\echo x > "$home_folder/switched"
        \\sleep 60
    , "");
    var options = try optionsFor(&computer, argv);
    options.there = .{ .path = try computer.join(".local/bin/claude"), .starts = true };
    const one = try Install.start(testing.allocator, io, .claude, options);
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (computer.exists("switched")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NeverSwitched;
    one.cancel();
    var buffer: [64]u8 = undefined;
    _ = computer.tmp.dir.readFile(io, ".local/bin/claude", &buffer) catch return error.TheAgentIsGone;
}

test "maker_install: Cancel leaves what another program puts there meanwhile, and names it" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, ".local/bin");
    try computer.tmp.dir.createDirPath(io, ".claude/downloads");
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, try computer.installer(
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 2000000
        \\sleep 60
    ,
        \\$loaded = hold "$home_folder\.claude\downloads\claude-9.9.9" 2000000
        \\Start-Sleep 60
    )));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 2_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    // The person runs the maker's line in a terminal too: this test is that other program.
    const theirs = try computer.tmp.dir.createFile(io, ".claude/downloads/claude-8.8.8", .{});
    defer theirs.close(io);
    try theirs.writeStreamingAll(io, "the first bytes");
    one.cancel();
    try expect(!computer.exists(".claude/downloads/claude-9.9.9"));
    try expect(computer.exists(".claude/downloads/claude-8.8.8"));
    try expect(std.mem.endsWith(u8, one.left, "claude-8.8.8"));
    var about = setup.aboutOffer(.claude);
    one.tell(&about);
    var buffer: [setup_trouble.max_sentence]u8 = undefined;
    const said = setup_trouble.sentence(&buffer, .cancelled, about);
    try expect(std.mem.find(u8, said, "claude-8.8.8") != null and std.mem.find(u8, said, "nothing is left") == null);
}

test "maker_install: Cancel leaves a whole program of another version, however small" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, ".local/bin");
    try computer.tmp.dir.createDirPath(io, ".claude/downloads");
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, try computer.installer(
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 2000000
        \\sleep 60
    ,
        \\$loaded = hold "$home_folder\.claude\downloads\claude-9.9.9" 2000000
        \\Start-Sleep 60
    )));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 2_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    // Another window of zigame was done: smaller than the download, and no link to it.
    try computer.write(".local/bin/claude", "a program that works");
    one.cancel();
    try expect(computer.exists(".local/bin/claude"));
    try expect(!computer.exists(".claude/downloads/claude-9.9.9"));
}

test "maker_install: Cancel leaves a file that another install writes under the same name" {
    if (is_windows) return error.SkipZigTest; // the system itself keeps it there
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, ".claude/downloads");
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, try computer.installer(
        \\hold "$home_folder/.claude/downloads/claude-9.9.9" 2000000
        \\sleep 60
    , "")));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (one.progress().arrived >= 2_000_000) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NothingArrived;
    const theirs = try computer.tmp.dir.openFile(io, ".claude/downloads/claude-9.9.9", .{ .mode = .read_write });
    defer theirs.close(io);
    one.cancel();
    try expect(computer.exists(".claude/downloads/claude-9.9.9"));
    try expect(std.mem.endsWith(u8, one.left, "claude-9.9.9"));
}

test "maker_install: Cancel takes Codex's half-unpacked release, and not the one a terminal unpacks" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const releases = ".codex/packages/standalone/releases";
    try computer.tmp.dir.createDirPath(io, releases);
    // As its installer names it: by the number of its own process.
    const one = try Install.start(testing.allocator, io, .codex, try optionsFor(&computer, try computer.installer(
        \\staging="$home_folder/.codex/packages/standalone/releases/.staging.0.150.0.$$"
        \\mkdir "$staging"
        \\echo half > "$staging/codex"
        \\echo x > "$home_folder/began"
        \\sleep 60
    ,
        \\$staging = "$home_folder\.codex\packages\standalone\releases\.staging.0.150.0.$PID"
        \\New-Item -ItemType Directory $staging | Out-Null
        \\Set-Content "$staging\codex.exe" half
        \\Set-Content "$home_folder\began" x
        \\Start-Sleep 60
    )));
    defer one.destroy();
    for (0..6000) |_| {
        try expect(one.pump() == null);
        if (computer.exists("began")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NeverBegan;
    try computer.write(releases ++ "/.staging.0.150.0.1/codex", "the first half");
    one.cancel();
    try expect(computer.exists(releases ++ "/.staging.0.150.0.1/codex"));
    var folder = try computer.tmp.dir.openDir(io, releases, .{ .iterate = true });
    defer folder.close(io);
    var count: usize = 0;
    var entries = folder.iterate();
    while (try entries.next(io)) |_| count += 1;
    try expectEqual(@as(usize, 1), count);
}

/// A look beside the window at `computer`, to its end.
fn lookBeside(computer: *StandIn) !void {
    const looker = try setup.Looker.start(testing.allocator, try computer.options(), .{});
    defer looker.destroy();
    for (0..6000) |_| {
        if (looker.poll()) |found| {
            var one = found;
            return one.deinit();
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.NeverLooked;
}

fn expectProxy(wanted: ?[]const u8) !void {
    var environ = try program_path.readEnviron(testing.allocator);
    defer environ.deinit();
    const named = environ.get("HTTPS_PROXY");
    if (wanted) |address| return testing.expectEqualStrings(address, named orelse return error.NoProxy);
    try expect(named == null);
}

test "maker_install: the system's proxy is given on, and forgotten when it is switched off" {
    program_path.forget();
    defer program_path.forget();
    // A computer whose environment names one is not asked.
    expectProxy(null) catch return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.proxy = .{ .address = "http://proxy.example:8080" };
    try lookBeside(&computer);
    try expectProxy("http://proxy.example:8080");
    computer.proxy = null;
    try lookBeside(&computer);
    try expectProxy(null);
}

test "maker_install: a program that never answers is not called ready" {
    if (is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.answer_limit_ms = 1000;
    try computer.write("bin/claude", "#!/bin/sh\nexec sleep 100\n");
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(.no_answer, found.of(.claude).condition);
}

test "maker_install: codex built from its source is no old one" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "codex-cli 0.0.0" });
    var found = try computer.look();
    defer found.deinit();
    try expect(found.of(.codex).condition == .ready);
}

test "maker_install: Cancel ends what the installer started too" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, try computer.installer(
        \\(sleep 3; echo late > "$home_folder/late") &
        \\echo x > "$home_folder/began"
        \\wait
    ,
        \\Set-Content "$home_folder\began" x
        \\cmd.exe /c ('ping -n 4 127.0.0.1 >nul & echo late>' + $home_folder + '\late')
    )));
    defer one.destroy();
    for (0..6000) |_| {
        if (computer.exists("began")) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    } else return error.NeverBegan;
    // The second program is there by then.
    try std.Io.sleep(io, .fromMilliseconds(500), .awake);
    one.cancel();
    try std.Io.sleep(io, .fromMilliseconds(4000), .awake);
    try expect(!computer.exists("late"));
}

test "maker_install: Codex's installer is told that nobody is there to answer a question" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const one = try Install.start(testing.allocator, io, .codex, try optionsFor(&computer, try computer.installer(
        "printf '%s' \"$CODEX_NON_INTERACTIVE\" > \"$home_folder/told\"",
        "Set-Content \"$home_folder\\told\" $env:CODEX_NON_INTERACTIVE",
    )));
    defer one.destroy();
    try expectEqual(maker_install.Ended.done, try finish(one));
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("1", std.mem.trim(u8, try computer.tmp.dir.readFile(io, "told", &buffer), " \r\n"));
}

test "maker_install: curl is told to load over https alone, and to follow no address without it" {
    if (is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.write("bin/curl",
        \\#!/bin/sh
        \\printf '%s\n' "$@" > "$HOME/asked"
        \\exit 7
        \\
    );
    try expectEqual(maker_install.Ended{ .failed = .no_network }, try runRecipe(&computer, &.{ "sh", "bash" }));
    var buffer: [1024]u8 = undefined;
    const asked = try computer.tmp.dir.readFile(io, "asked", &buffer);
    try expect(std.mem.find(u8, asked, "--proto\n=https\n") != null);
    try expect(std.mem.find(u8, asked, "--proto-redir\n=https\n") != null);
}

/// A server of this computer's that announces more than it sends, then hangs up.
const HalfAnswer = struct {
    listener: std.Io.net.Server,
    text: []const u8,

    fn answer(self: *HalfAnswer) void {
        const stream = self.listener.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        while (reader.interface.takeDelimiterInclusive('\n')) |line| {
            if (std.mem.eql(u8, line, "\r\n")) break;
        } else |_| return;
        var out_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);
        writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ self.text.len + 500, self.text }) catch return;
        writer.interface.flush() catch return;
    }
};

test "maker_install: Windows never runs a script that came by half" {
    if (!is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.tmp.dir.createDirPath(io, "temp");
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server: HalfAnswer = .{
        .listener = try address.listen(io, .{}),
        .text = try std.fmt.allocPrint(computer.arena.allocator(), "Set-Content '{s}\\installed' x\r\n", .{computer.path}),
    };
    defer server.listener.deinit(io);
    const thread = try std.Thread.spawn(.{}, HalfAnswer.answer, .{&server});
    defer {
        // Where nobody asked, it still waits for one.
        if (server.listener.socket.address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        thread.join();
    }
    var argv: [maker_install.max_argv][]const u8 = undefined;
    var text: maker_install.CommandText = undefined;
    const page = try std.fmt.allocPrint(computer.arena.allocator(), "http://127.0.0.1:{d}/install.ps1", .{server.listener.socket.address.getPort()});
    const line = maker_install.command(.{ .script = page, .display = "", .host = "" }, try computer.join("temp"), &argv, &text);
    const one = try Install.start(testing.allocator, io, .claude, try optionsFor(&computer, line));
    defer one.destroy();
    try expectEqual(maker_install.Ended{ .failed = .broke_off }, try finish(one));
    try expect(!computer.exists("installed"));
}

test "maker_install: Windows' own PowerShell is not led to the modules of PowerShell 7" {
    if (!is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    var environ = try program_path.readEnviron(testing.allocator);
    defer environ.deinit();
    // As when zigame is started from PowerShell 7.
    try environ.put("PSModulePath", "C:\\of-powershell-7\\Modules");
    var options = try optionsFor(&computer, try computer.installer("", "Set-Content \"$home_folder\\modules\" $env:PSModulePath"));
    options.environ = &environ;
    const one = try Install.start(testing.allocator, io, .codex, options);
    defer one.destroy();
    try expectEqual(maker_install.Ended.done, try finish(one));
    var buffer: [4096]u8 = undefined;
    const modules = try computer.tmp.dir.readFile(io, "modules", &buffer);
    try expect(std.mem.find(u8, modules, "of-powershell-7") == null);
}

test "maker_install: a server's error page is never run, even one that looks like a script" {
    if (is_windows) return error.SkipZigTest;
    var computer = try StandIn.init();
    defer computer.deinit();
    // As the real curl: without `-f` an error's page is a page like any other, and it ends well.
    try computer.write("bin/curl",
        \\#!/bin/sh
        \\code=0
        \\while [ $# -gt 0 ]; do
        \\  case $1 in --*) ;; -o) file=$2 ;; -*f*) code=22 ;; esac
        \\  shift
        \\done
        \\printf '#!/bin/bash\necho x > "$HOME/installed"\n' > "$file"
        \\exit $code
        \\
    );
    try expectEqual(maker_install.Ended{ .failed = .refused }, try runRecipe(&computer, &.{ "sh", "bash" }));
    try expect(!computer.exists("installed"));
}
