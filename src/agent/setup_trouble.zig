//! **What can go wrong while an agent is set up**, each with one sentence in plain
//! words and the button that comes next. Every door says the same: the card in the
//! chat, `zigame agent-setup` and `zigame doctor`.
//!
//! ⚠ **A trouble is told from facts, never from a system's words.** Windows and
//! PowerShell speak the person's language, so an error's text is looked at only
//! where a maker's own script wrote it. What is looked at first: whether the
//! installer's script came at all (`Fetch`), how much of the download arrived, how
//! much room there is, whether the folder can be written to, and what the program
//! does when it is started.
const std = @import("std");
const installed_by = @import("installed_by.zig");

/// What went wrong.
pub const Trouble = enum {
    /// The maker's address could not be reached at all.
    no_network,
    /// Something between this computer and the maker wants a name and password.
    proxy,
    /// The connection was there, but what guards it is not trusted here.
    not_trusted,
    /// The maker's address answered with a refusal, or with a page in place of
    /// its installer.
    refused,
    /// It came in part and then stopped.
    broke_off,
    /// What came is not what the maker published.
    damaged,
    /// Too little room for it.
    no_space,
    /// The person may not write where it goes.
    no_rights,
    /// The system does not let the installer or the program run.
    blocked,
    /// The computer has too little memory free.
    no_memory,
    /// The maker has no program for this system.
    no_system,
    /// Neither `curl` nor `wget` is there to load it with.
    no_loader,
    /// The shell the installer is written for is not there.
    no_shell,
    /// Another window of zigame installs it already.
    under_way,
    /// Another program has a file open where it goes.
    in_use,
    /// It needs Node.js first.
    no_node,
    /// The installer said it was done, and the program is not where it goes.
    not_found_after,
    /// The program is there and does not start.
    does_not_start,
    /// The program is there and starts, and then says nothing.
    no_answer,
    /// The program is there and older than the editor can talk to.
    too_old,
    /// The person pressed Cancel.
    cancelled,
    /// The browser part of signing in ended without an account.
    sign_in_ended,
    /// None of the above: the maker's own words are one click away.
    unknown,

    /// The button that comes next. A program that a package manager brought is put
    /// right by that one (`About.command`), never by a second copy beside it.
    pub fn next(self: Trouble, about: About) Next {
        return switch (self) {
            .no_network, .proxy, .broke_off, .damaged, .in_use, .no_space, .no_memory, .no_loader, .no_shell, .cancelled, .unknown, .refused, .not_trusted => .try_again,
            .no_rights, .no_system, .no_node => .other_agent,
            .blocked, .not_found_after, .under_way, .no_answer => .look_again,
            .does_not_start => if (about.by == .maker) .reinstall else .look_again,
            .too_old => if (about.by == .maker) .update else .look_again,
            .sign_in_ended => .sign_in,
        };
    }
};

/// What the first button of a trouble does. "Another agent" stands beside it always, so
/// no trouble is a dead end.
pub const Next = enum {
    try_again,
    look_again,
    update,
    reinstall,
    sign_in,
    other_agent,

    /// The words on it.
    pub fn label(self: Next) []const u8 {
        return switch (self) {
            .try_again => "Try again",
            .look_again => "Look again",
            .update => "Update it",
            .reinstall => "Install it again",
            .sign_in => "Sign in again",
            .other_agent => "Pick another agent",
        };
    }
};

/// Whose program and where it comes from, for the sentences.
pub const About = struct {
    /// "Claude Code".
    name: []const u8,
    /// "Anthropic".
    maker: []const u8,
    /// "claude.ai".
    host: []const u8,
    /// How much room it needs, in megabytes, and how much there is.
    needs_mb: u64 = 0,
    free_mb: ?u64 = null,
    /// The folder it goes to, as the person writes it.
    folder: []const u8 = "",
    /// What a stopped install did not take away, by its whole path (`maker_install`).
    left: []const u8 = "",
    /// The version that is there, and the least one that will do.
    version: []const u8 = "",
    least_version: []const u8 = "",
    /// Who brought the program that is there, and the command that updates it that way
    /// (`installed_by.updateCommand`), shown under the sentence.
    by: installed_by.Manager = .maker,
    command: []const u8 = "",
    /// What finds it once it is put right elsewhere: the card's button. A terminal has none.
    again: []const u8 = "press Look again",
    /// This computer's settings leave the proxy to a script (`util/system_proxy.zig`).
    proxy_by_script: bool = false,
};

/// The longest `sentence` writes.
pub const max_sentence = 480;

/// Said after a download that failed where a script names the proxy.
pub const script_words = " This computer gets its proxy from a script, which zigame cannot read: that may be why. Ask who looks after the network for the proxy's address, and enter it in the system's settings.";

/// **One sentence or two for `trouble`**: what happened, and what helps. Never an
/// error's name, never a code.
pub fn sentence(buffer: *[max_sentence]u8, trouble: Trouble, about: About) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    write(&writer, trouble, about) catch return writer.buffered(); // cut at a word too long for the card
    if (about.proxy_by_script) switch (trouble) {
        .no_network, .not_trusted, .refused, .broke_off => writer.writeAll(script_words) catch return writer.buffered(),
        else => {},
    };
    return writer.buffered();
}

fn write(out: *std.Io.Writer, trouble: Trouble, about: About) std.Io.Writer.Error!void {
    switch (trouble) {
        .no_network => try out.print("zigame could not reach {s}. Is this computer online? If it is, a firewall or a filter may stand between.", .{about.host}),
        .proxy => try out.print("The network here asks for a name and a password before it lets anything reach {s}. That is usual at a company or a school: ask who looks after it, or use another network.", .{about.host}),
        .not_trusted => try out.print("The connection to {s} is not safe on this network, so nothing was loaded. Check this computer's date and time, or use another network.", .{about.host}),
        .refused => try out.print("{s} did not give out its installer. {s} may not offer {s} in your country, or its page is down for the moment.", .{ about.host, about.maker, about.name }),
        .broke_off => try out.writeAll("The download broke off before it was whole. Nothing was installed, and trying again starts it anew."),
        .damaged => try out.print("What arrived is not what {s} published, so it was thrown away. Trying again mostly helps.", .{about.maker}),
        .no_space => {
            try out.print("There is too little room on this computer: {s} needs about ", .{about.name});
            try writeSize(out, about.needs_mb);
            if (about.free_mb) |free| {
                try out.writeAll(" while it installs, and ");
                try writeSize(out, free);
                try out.writeAll(" are free");
            } else try out.writeAll(" while it installs");
            try out.writeAll(". Make some room, then try again.");
        },
        .no_rights => try out.print("Your account may not write to {s}, where {s} goes. Whoever looks after this computer can change that.", .{ if (about.folder.len > 0) about.folder else "your home folder", about.name }),
        .blocked => try out.print("This computer does not let {s} run: its protection, or a rule of whoever looks after it, stopped it. Once it is allowed, {s}.", .{ about.name, about.again }),
        .no_memory => try out.print("This computer ran out of memory while {s} was being installed. Close some programs, then try again.", .{about.name}),
        .no_system => try out.print("{s} makes no {s} that runs on this computer: its system or its processor is another one, or too old.", .{ about.maker, about.name }),
        .no_loader => try out.writeAll("This system has no curl, nor a wget that can load the installer. Install curl with your system's software manager, then try again."),
        .no_shell => try out.print("{s}'s installer needs bash, and this system has none. Install it with your system's software manager, then try again.", .{about.maker}),
        .under_way => try out.print("Another window of zigame is installing {s} already. When it is done there, {s}.", .{ about.name, about.again }),
        .in_use => try out.print("Another program holds the files of {s}, a virus scanner most of all. Nothing was changed: wait a moment, then try again.", .{about.name}),
        .no_node => try out.print("{s} needs Node.js, a free program, and this computer has none. Another agent brings all it needs.", .{about.name}),
        .not_found_after => try out.print("{s}'s installer said it was done, but the program is not where it should be. Your virus protection may have taken it away.", .{about.maker}),
        .does_not_start => {
            try out.print("{s} is on this computer, but it does not start. Installing it again mostly helps", .{about.name});
            try writeTheWay(out, about);
        },
        .no_answer => try out.print("{s} is on this computer and starts, but it does not answer. Your virus protection may still be looking at it: wait a moment, then {s}.", .{ about.name, about.again }),
        .too_old => {
            try out.print("The {s} on this computer", .{about.name});
            if (about.version.len > 0) try out.print(" is version {s},", .{about.version}) else try out.writeAll(" is");
            try out.writeAll(" too old for zigame");
            if (about.least_version.len > 0) try out.print(", which needs {s} or later", .{about.least_version});
            try writeTheWay(out, about);
        },
        .cancelled => if (about.left.len == 0)
            try out.writeAll("Stopped. Nothing was installed, and nothing is left behind.")
        else
            try out.print("Stopped. What this install had loaded is gone again, but {s} is still there: it is complete, or another program is putting it there.", .{about.left}),
        .sign_in_ended => try out.print("The sign-in ended before {s} knew your account. Your browser may still show where it stopped.", .{about.name}),
        .unknown => try out.print("{s} could not be installed, and its installer did not say why in a way zigame understands. Its own words may help, and trying again sometimes does.", .{about.name}),
    }
}

/// The end of a sentence about a program that is there: how it is put right by the way
/// it came. The command itself stands under it, whole, to be copied.
fn writeTheWay(out: *std.Io.Writer, about: About) std.Io.Writer.Error!void {
    if (about.by == .maker) return out.writeAll(".");
    if (about.command.len > 0) return out.print(". It came with {s}: run this in a terminal, then {s}.", .{ about.by.label(), about.again });
    try out.print(". It did not come with its maker's installer: update it the way it was installed, then {s}.", .{about.again});
}

/// "330 MB" or "1.2 GB".
pub fn writeSize(out: *std.Io.Writer, megabytes: u64) std.Io.Writer.Error!void {
    if (megabytes < 1000) return out.print("{d} MB", .{megabytes});
    return out.print("{d}.{d} GB", .{ megabytes / 1000, megabytes % 1000 / 100 });
}

// ─── From a fact to a trouble ────────────────────────────────────────────────

/// How loading the maker's script went, on its own: the wrapper of
/// `maker_install.zig` ends with one of these when it did not get that far, so a
/// script that never came is not taken for one that failed.
pub const Fetch = struct {
    /// `curl`'s own codes start here (POSIX): 100 + 6 is "could not resolve host".
    pub const curl_base: u8 = 100;
    /// Neither curl nor wget.
    pub const no_loader: u8 = 90;
    /// wget failed; it says why only in words.
    pub const wget: u8 = 91;
    /// What came is a web page, not a script.
    pub const page: u8 = 92;
    /// PowerShell's codes: a request with no answer, one that was refused, one a
    /// proxy stopped, and one whose certificate is not trusted.
    pub const no_answer: u8 = 93;
    pub const refused: u8 = 94;
    pub const proxy: u8 = 95;
    pub const not_trusted: u8 = 96;
    /// Fewer bytes came than were announced.
    pub const broke_off: u8 = 97;
    /// The shell the script is written for is not there.
    pub const no_shell: u8 = 98;
    /// Of zigame's own text for Windows: the disk is full, whatever the system says in
    /// its own language.
    pub const no_space: u8 = 89;
    /// The system does not let what was unpacked run (Git's, `setup_git.zig`).
    pub const blocked: u8 = 88;
    /// What was unpacked is no program, or not the one it should be.
    pub const damaged: u8 = 87;
    /// Its folder did not get its name: a program has a file in it open.
    pub const in_use: u8 = 86;
};

/// The trouble an exit code of the wrapper names, or null for one of the script's own.
pub fn ofFetch(code: i32) ?Trouble {
    return switch (code) {
        Fetch.no_loader => .no_loader,
        Fetch.no_shell => .no_shell,
        Fetch.broke_off => .broke_off,
        Fetch.no_space => .no_space,
        Fetch.blocked => .blocked,
        Fetch.damaged => .damaged,
        Fetch.in_use => .in_use,
        Fetch.wget, Fetch.no_answer => .no_network,
        Fetch.page, Fetch.refused => .refused,
        Fetch.proxy => .proxy,
        Fetch.not_trusted => .not_trusted,
        Fetch.curl_base + 5, Fetch.curl_base + 97 => .proxy, // the proxy's name does not resolve; its handshake failed
        Fetch.curl_base + 6, Fetch.curl_base + 7, Fetch.curl_base + 28 => .no_network,
        // An address without https, an answer that is none, more redirects than anybody needs.
        Fetch.curl_base + 1, Fetch.curl_base + 22, Fetch.curl_base + 47 => .refused,
        Fetch.curl_base + 35, Fetch.curl_base + 51, Fetch.curl_base + 58, Fetch.curl_base + 60, Fetch.curl_base + 77 => .not_trusted,
        Fetch.curl_base + 18, Fetch.curl_base + 52, Fetch.curl_base + 55, Fetch.curl_base + 56, Fetch.curl_base + 92 => .broke_off,
        Fetch.curl_base + 23 => .no_space,
        else => if (code > Fetch.curl_base and code < Fetch.curl_base + 100) .no_network else null,
    };
}

/// What is known once a maker's script itself has failed.
pub const Facts = struct {
    exit_code: i32,
    /// Whether the maker's own script was running: its codes mean nothing here, and one of
    /// them may be a number the loader uses.
    script_began: bool = false,
    /// No maker's script at all: it is zigame's own text to the end, and so is each code.
    all_ours: bool = false,
    /// Free room where it goes, in bytes, now that it ended; null when nobody could look.
    free_bytes: ?u64 = null,
    /// The bytes of the download that arrived, and about how many it has.
    arrived: u64 = 0,
    expected: u64 = 0,
    /// What arrived was moved on: it was whole.
    placing: bool = false,
    /// The last lines it printed.
    said: []const u8 = "",
};

/// `STATUS_ILLEGAL_INSTRUCTION`.
const illegal_instruction: i32 = @bitCast(@as(u32, 0xC000001D));

/// Less room than this left at the end is why it failed.
const no_room_bytes = 20 * 1000 * 1000;

/// Whether `arrived` may be all of a download of about `expected` bytes: a maker's next
/// version is a little smaller or larger.
pub fn nearlyAll(arrived: u64, expected: u64) bool {
    return arrived >= expected - expected / 10;
}

/// **Why a maker's script failed**, from what can be measured first and from its own
/// (English) words after that.
pub fn ofFailure(facts: Facts) Trouble {
    // 128 + SIGKILL: on Linux that is the kernel, short of memory. First, for as curl's own
    // code it would be 37, a file:// address, which is never asked for.
    if (facts.exit_code == 137) return .no_memory;
    // Nothing of the program can have come before the script that loads it.
    if (facts.all_ours or (!facts.script_began and facts.arrived == 0)) if (ofFetch(facts.exit_code)) |trouble| return trouble;
    // 128 + SIGILL, and Windows' name for it: a program of a newer processor.
    if (facts.exit_code == 132 or facts.exit_code == illegal_instruction) return .no_system;
    if (facts.free_bytes) |free| if (free < no_room_bytes) return .no_space;
    // It got some way and stopped. How far says nothing: the network goes at 90 % as at 10 %.
    const on_the_way = facts.arrived > 0 and !facts.placing and !nearlyAll(facts.arrived, facts.expected);
    for (own_words) |row| {
        for (row.words) |words| {
            if (std.ascii.findIgnoreCase(facts.said, words) == null) continue;
            // Claude Code's says the same of an address it never reached and of one that went silent.
            return if (row.trouble == .no_network and on_the_way) .broke_off else row.trouble;
        }
    }
    return if (on_the_way) .broke_off else .unknown;
}

/// The words the three scripts write themselves, looked up in them on 2026-12-23, and
/// the ones curl, tar and the shells say on every system.
const own_words = [_]struct { trouble: Trouble, words: []const []const u8 }{
    .{ .trouble = .no_space, .words = &.{ "No space left on device", "not enough space", "ENOSPC", "disk is full" } },
    .{ .trouble = .damaged, .words = &.{ "Checksum verification failed", "checksum did not match", "Security Halt", "decompression failed", "ZIP bad CRC", "Truncated ZIP" } },
    .{ .trouble = .no_system, .words = &.{ "does not support 32-bit", "64-bit version of Windows", "Unsupported architecture", "Unsupported CPU", "Unsupported operating system", "require glibc", "not found in manifest" } },
    .{ .trouble = .refused, .words = &.{ "not available in your region", "unexpected content" } },
    .{ .trouble = .blocked, .words = &.{ "ConstrainedLanguage", "language mode", "0x800711C7", "Operation not permitted" } },
    .{ .trouble = .no_memory, .words = &.{ "out of memory", "Killed: 9", "exit code 137" } },
    .{ .trouble = .no_rights, .words = &.{ "Permission denied", "UnauthorizedAccess", "Access to the path", "check directory permissions", "EACCES" } },
    .{ .trouble = .no_network, .words = &.{ "Could not resolve host", "Network or DNS issue", "Failed to get latest version", "Failed to connect", "Failed to download binary", "Could not fetch GitHub release metadata" } },
    .{ .trouble = .broke_off, .words = &.{ "Download failed", "timed out", "transfer closed", "Connection reset", "not closed cleanly", "unexpected eof" } },
};

/// Whether a CLI's last words say that it does not know what the editor asked of it:
/// then it is older than that, whatever its version says.
pub fn saysTooOld(said: []const u8) bool {
    for ([_][]const u8{ "unknown option", "unexpected argument", "unrecognized subcommand", "unknown command", "Unknown argument", "unknown flag", "flag provided but not defined", "invalid choice" }) |words| {
        if (std.ascii.findIgnoreCase(said, words) != null) return true;
    }
    return false;
}

test {
    _ = @import("setup_trouble_tests.zig");
}
