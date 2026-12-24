//! What can go wrong while an agent is set up: **no trouble lacks its sentence or its
//! button**, none of them shows an error's name, and each is told from facts.
const std = @import("std");
const api = @import("api.zig");
const setup = @import("setup.zig");
const setup_trouble = @import("setup_trouble.zig");
const installed_by = @import("installed_by.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const Fetch = setup_trouble.Fetch;
const Trouble = setup_trouble.Trouble;

test "setup_trouble: every trouble has a sentence for a person and a button that goes on" {
    for (std.enums.values(Trouble)) |trouble| {
        for (std.enums.values(installed_by.Manager)) |by| {
            var about = setup.aboutOffer(.codex);
            about.by = by;
            about.command = if (by == .npm) "npm install -g @openai/codex@latest" else "";
            about.free_mb = 120;
            about.version = "0.30.0";
            about.least_version = "0.122.0";
            var buffer: [setup_trouble.max_sentence]u8 = undefined;
            const said = setup_trouble.sentence(&buffer, trouble, about);
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(trouble), said });
            // Whole, with its full stop: nothing was cut at the buffer's end.
            try expect(said.len > 20 and (said[said.len - 1] == '.' or said[said.len - 1] == '?'));
            for ([_][]const u8{ "error", "exit code", "null", "see the log", "Unexpected", "{", "  " }) |raw| {
                try expect(std.ascii.findIgnoreCase(said, raw) == null);
            }
            const next = trouble.next(about);
            try expect(next.label().len > 0);
            // A program another manager brought never gets a second copy beside it.
            if (by != .maker) try expect(next != .update and next != .reinstall);
        }
    }
}

test "setup_trouble: a download that failed says that the proxy is a script's, for every maker, and nothing else does" {
    for (std.enums.values(Trouble)) |trouble| {
        const from_the_network = switch (trouble) {
            .no_network, .not_trusted, .refused, .broke_off => true,
            else => false,
        };
        for (std.enums.values(api.Provider)) |provider| {
            var about = setup.aboutOffer(provider);
            var buffer: [setup_trouble.max_sentence]u8 = undefined;
            try expect(!std.mem.endsWith(u8, setup_trouble.sentence(&buffer, trouble, about), setup_trouble.script_words));
            about.proxy_by_script = true;
            const said = setup_trouble.sentence(&buffer, trouble, about);
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(trouble), said });
            // Its end is there: the longest still fits.
            try expectEqual(from_the_network, std.mem.endsWith(u8, said, setup_trouble.script_words));
        }
    }
}

test "setup_trouble: a script that never came says why, by the loader's own code" {
    const cases = [_]struct { code: i32, trouble: Trouble }{
        .{ .code = Fetch.curl_base + 6, .trouble = .no_network },
        .{ .code = Fetch.curl_base + 7, .trouble = .no_network },
        .{ .code = Fetch.curl_base + 28, .trouble = .no_network },
        .{ .code = Fetch.curl_base + 5, .trouble = .proxy },
        .{ .code = Fetch.curl_base + 18, .trouble = .broke_off },
        .{ .code = Fetch.curl_base + 22, .trouble = .refused },
        .{ .code = Fetch.curl_base + 60, .trouble = .not_trusted },
        .{ .code = Fetch.curl_base + 23, .trouble = .no_space },
        .{ .code = Fetch.wget, .trouble = .no_network },
        .{ .code = Fetch.no_loader, .trouble = .no_loader },
        .{ .code = Fetch.page, .trouble = .refused },
        .{ .code = Fetch.no_answer, .trouble = .no_network },
        .{ .code = Fetch.refused, .trouble = .refused },
        .{ .code = Fetch.proxy, .trouble = .proxy },
        .{ .code = Fetch.not_trusted, .trouble = .not_trusted },
    };
    for (cases) |case| {
        errdefer std.debug.print("code {d}\n", .{case.code});
        try expectEqual(case.trouble, setup_trouble.ofFailure(.{ .exit_code = case.code }));
    }
    try expect(setup_trouble.ofFetch(1) == null);
}

test "setup_trouble: what was measured comes before what was said" {
    // The disk is full, whatever language the system said it in.
    try expectEqual(.no_space, setup_trouble.ofFailure(.{ .exit_code = 1, .free_bytes = 3 * 1000 * 1000, .said = "Permission denied" }));
    try expectEqual(.no_memory, setup_trouble.ofFailure(.{ .exit_code = 137 }));
    try expectEqual(.broke_off, setup_trouble.ofFailure(.{ .exit_code = 1, .arrived = 40, .expected = 330 }));
    try expectEqual(.unknown, setup_trouble.ofFailure(.{ .exit_code = 1, .arrived = 330, .expected = 330 }));
}

test "setup_trouble: a download that stops late broke off, as one that stops early does" {
    const mb = 1000 * 1000;
    // Whatever language the words are in; the last tenth may be another version's size.
    const unknown_words = "Une connexion existante a dû être fermée par l'hôte distant.";
    for ([_]u64{ 1, 10, 27, 37, 47 }) |arrived| {
        errdefer std.debug.print("{d} of 53 MB\n", .{arrived});
        try expectEqual(.broke_off, setup_trouble.ofFailure(.{ .exit_code = 1, .script_began = true, .arrived = arrived * mb, .expected = 53 * mb, .said = unknown_words }));
        // zigame's own text for Git says it by its code, to the last byte.
        try expectEqual(.broke_off, setup_trouble.ofFailure(.{ .exit_code = Fetch.broke_off, .all_ours = true, .arrived = arrived * mb, .expected = 53 * mb }));
    }
    try expectEqual(.broke_off, setup_trouble.ofFailure(.{ .exit_code = Fetch.broke_off, .all_ours = true, .arrived = 52 * mb, .expected = 53 * mb }));
    // A maker's script has its own codes, and one of them may be that number.
    try expectEqual(.unknown, setup_trouble.ofFailure(.{ .exit_code = Fetch.broke_off, .script_began = true, .arrived = 52 * mb, .expected = 53 * mb }));
    // What came was whole and is being put in its place: that is another trouble.
    try expectEqual(.unknown, setup_trouble.ofFailure(.{ .exit_code = 1, .script_began = true, .arrived = 40 * mb, .expected = 53 * mb, .placing = true }));
    // Claude Code's says one thing of an address nobody answers at and of one that went silent.
    const claude = "Failed to download binary: The operation has timed out.";
    try expectEqual(.no_network, setup_trouble.ofFailure(.{ .exit_code = 1, .script_began = true, .expected = 230 * mb, .said = claude }));
    try expectEqual(.broke_off, setup_trouble.ofFailure(.{ .exit_code = 1, .script_began = true, .arrived = 160 * mb, .expected = 230 * mb, .said = claude }));
}

test "setup_trouble: the makers' own words are known" {
    const cases = [_]struct { said: []const u8, trouble: Trouble }{
        .{ .said = "Checksum verification failed", .trouble = .damaged },
        .{ .said = "Windows 32-bit: Claude Code does not support 32-bit Windows.", .trouble = .no_system },
        .{ .said = "Claude Code is not available in your region", .trouble = .refused },
        .{ .said = "tar: write error: No space left on device", .trouble = .no_space },
        .{ .said = "mkdir: cannot create directory: Permission denied", .trouble = .no_rights },
        .{ .said = "curl: (92) HTTP/2 stream 1 was not closed cleanly: INTERNAL_ERROR (err 2)", .trouble = .broke_off },
        .{ .said = "curl: (56) OpenSSL SSL_read: error:0A000126:SSL routines::unexpected eof while reading, errno 0", .trouble = .broke_off },
        .{ .said = "mingw64/bin/git.exe: ZIP decompression failed (-3)", .trouble = .damaged },
        .{ .said = "Something nobody has seen", .trouble = .unknown },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.said});
        try expectEqual(case.trouble, setup_trouble.ofFailure(.{ .exit_code = 1, .said = case.said }));
    }
}

test "setup_trouble: a CLI that does not know what it is asked is too old, not broken" {
    try expect(setup_trouble.saysTooOld("error: unknown option '--permission-prompt-tool'"));
    try expect(setup_trouble.saysTooOld("error: unexpected argument '--json' found"));
    try expect(!setup_trouble.saysTooOld("Error: invalid API key"));
}

test "setup_trouble: a program npm brought is updated with npm's own command, one its maker brought by a button" {
    var buffer: [setup_trouble.max_sentence]u8 = undefined;
    var about = setup.aboutOffer(.codex);
    about.version = "0.30.0";
    about.least_version = "0.122.0";
    try testing.expectEqualStrings("The Codex on this computer is version 0.30.0, too old for zigame, which needs 0.122.0 or later.", setup_trouble.sentence(&buffer, .too_old, about));
    try expectEqual(.update, Trouble.too_old.next(about));
    about.by = .npm;
    about.command = "npm install -g @openai/codex@latest";
    try testing.expectEqualStrings("The Codex on this computer is version 0.30.0, too old for zigame, which needs 0.122.0 or later. It came with npm: run this in a terminal, then press Look again.", setup_trouble.sentence(&buffer, .too_old, about));
    try expectEqual(.look_again, Trouble.too_old.next(about));
}
