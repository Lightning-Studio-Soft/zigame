//! **Every computer a newcomer may have**, as stand-ins: what is found on it, and that
//! there is always a next step. The states are the ones of the first start: nothing
//! there, an agent that works, one that is signed out, too old, broken, off the PATH or
//! somebody else's program, several of them, and the project's own one gone.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const setup = @import("setup.zig");
const setup_trouble = @import("setup_trouble.zig");
const installed_by = @import("installed_by.zig");
const stand_ins = @import("setup_stand_ins.zig");
const StandIn = stand_ins.StandIn;

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

test "setup: with nothing on the computer the question comes, and Git is said to be missing" {
    var computer = try StandIn.init();
    defer computer.deinit();
    computer.git = .missing;
    var found = try computer.look();
    defer found.deinit();
    for (std.enums.values(api.Provider)) |provider| try expectEqual(setup.Condition.missing, found.of(provider).condition);
    try expectEqual(setup.Step.choose, found.step(null));
    try expectEqual(setup.Step.choose, found.step(.claude));
    try expect(!found.git.works());
    try expect(found.git.words().len > 0);
}

test "setup: an agent that is there and signed in is simply used" {
    for ([_]struct { provider: api.Provider, version: []const u8 }{
        .{ .provider = .claude, .version = "2.1.357 (Claude Code)" },
        .{ .provider = .codex, .version = "codex-cli 0.180.0" },
        .{ .provider = .antigravity, .version = "1.6.3" },
    }) |one| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(one.provider, .{ .version = one.version });
        var found = try computer.look();
        defer found.deinit();
        try expectEqual(setup.Condition.ready, found.of(one.provider).condition);
        try expectEqual(setup.Step{ .use = one.provider }, found.step(null));
        try expectEqual(@as(usize, 1), found.working());
    }
}

test "setup: one that knows no account asks for its sign-in, and nothing else" {
    for ([_]struct { provider: api.Provider, version: []const u8 }{
        .{ .provider = .claude, .version = "2.1.357 (Claude Code)" },
        .{ .provider = .codex, .version = "codex-cli 0.180.0" },
        .{ .provider = .antigravity, .version = "1.6.3" },
    }) |one| {
        errdefer std.debug.print("{s}\n", .{@tagName(one.provider)});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(one.provider, .{ .version = one.version, .signed_in = false });
        var found = try computer.look();
        defer found.deinit();
        try expectEqual(setup.Step{ .sign_in = one.provider }, found.step(null));
    }
}

test "setup: one that is too old is said to be, with its number and the way to update it" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "codex-cli 0.30.0" });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .repair = .{ .provider = .codex, .trouble = .too_old } }, found.step(null));
    const about = found.about(.codex);
    try testing.expectEqualStrings("0.30.0", about.version);
    try testing.expectEqualStrings("0.122.0", about.least_version);
    // Nobody knows who put it into that folder: no second copy beside it.
    try expectEqual(installed_by.Manager.other, about.by);
    try expectEqual(setup_trouble.Next.look_again, setup_trouble.Trouble.too_old.next(about));
}

test "setup: too old by npm says npm's command, too old by its maker has the button" {
    {
        var computer = try StandIn.init();
        defer computer.deinit();
        const below = if (is_windows) "AppData/Roaming/npm" else ".npm-global/lib/node_modules/@openai/codex/bin";
        try computer.put(.codex, .{ .version = "codex-cli 0.30.0", .folder = below });
        if (!is_windows) {
            // As npm does: a link in its bin folder.
            const real = try computer.join(".npm-global/lib/node_modules/@openai/codex/bin/codex");
            try computer.tmp.dir.symLink(io, real, "bin/codex", .{});
        }
        var found = try computer.look();
        defer found.deinit();
        const about = found.about(.codex);
        try expectEqual(installed_by.Manager.npm, about.by);
        try testing.expectEqualStrings("npm install -g @openai/codex@latest", about.command);
    }
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "codex-cli 0.30.0", .folder = if (is_windows) "AppData/Local/Programs/OpenAI/Codex/bin" else ".local/bin" });
    var found = try computer.look();
    defer found.deinit();
    const about = found.about(.codex);
    try expectEqual(installed_by.Manager.maker, about.by);
    try testing.expectEqualStrings("", about.command);
    try expectEqual(setup_trouble.Next.update, setup_trouble.Trouble.too_old.next(about));
}

test "setup: one that does not start is said to be there and broken" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "", .broken = true });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .repair = .{ .provider = .claude, .trouble = .does_not_start } }, found.step(null));
    try expect(!found.there(.claude).?.starts);
}

test "setup: an Antigravity CLI that does not start in its maker's folder is that one, broken; another agy is not" {
    for ([_][]const u8{ if (is_windows) "AppData/Local/agy/bin" else ".local/bin", "bin" }, [_]bool{ true, false }) |folder, is_theirs| {
        errdefer std.debug.print("in {s}\n", .{folder});
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(.antigravity, .{ .version = "", .broken = true, .folder = folder });
        var found = try computer.look();
        defer found.deinit();
        const wanted: setup.Condition = if (is_theirs) .does_not_start else .missing;
        try expectEqual(wanted, found.of(.antigravity).condition);
        // An install puts the broken one aside; another program is none of its business.
        try expectEqual(is_theirs, found.there(.antigravity) != null);
    }
}

test "setup: one that works is not hidden by a broken one of the same name before it" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "", .broken = true });
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .folder = ".local/bin" });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .use = .claude }, found.step(null));
    try expect(std.mem.find(u8, found.of(.claude).found.executable.?, ".local") != null);
}

test "setup: what an installer has just put in its place is found without a new terminal" {
    // Each maker's own folder, none of which is on the PATH this program was started with.
    for ([_]struct { provider: api.Provider, version: []const u8, folder: []const u8 }{
        .{ .provider = .claude, .version = "2.1.357 (Claude Code)", .folder = ".local/bin" },
        .{ .provider = .codex, .version = "codex-cli 0.180.0", .folder = if (is_windows) "AppData/Local/Programs/OpenAI/Codex/bin" else ".local/bin" },
        .{ .provider = .antigravity, .version = "1.6.3", .folder = if (is_windows) "AppData/Local/agy/bin" else ".local/bin" },
    }) |one| {
        errdefer std.debug.print("{s} in {s}\n", .{ @tagName(one.provider), one.folder });
        var computer = try StandIn.init();
        defer computer.deinit();
        try computer.put(one.provider, .{ .version = one.version, .folder = one.folder });
        var found = try computer.look();
        defer found.deinit();
        try expectEqual(setup.Step{ .use = one.provider }, found.step(null));
    }
}

test "setup: another program of the same name is no agent" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.codex, .{ .version = "Codex Library Manager" });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Condition.missing, found.of(.codex).condition);
    try expectEqual(setup.Step.choose, found.step(null));
    try expect(found.of(.codex).found.other_program != null);
    // An install is none of its business: it is not updated, and does not stand aside.
    try expect(found.there(.codex) == null);
    try expect(!found.isManaged(.codex));
}

test "setup: of two that work the one used last comes first, and a pick of the person's before both" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    try computer.put(.codex, .{ .version = "codex-cli 0.180.0" });
    try computer.write(".claude/history.jsonl", "");
    try computer.write(".codex/history.jsonl", "");
    try setDate(&computer, ".claude/history.jsonl", 1_700_000_000);
    try setDate(&computer, ".codex/history.jsonl", 1_800_000_000);
    {
        var found = try computer.look();
        defer found.deinit();
        try expectEqual(@as(usize, 2), found.working());
        try expectEqual(setup.Step{ .use = .codex }, found.step(null));
        try expectEqual(setup.Step{ .use = .claude }, found.step(.claude));
    }
    try setDate(&computer, ".claude/history.jsonl", 1_900_000_000);
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .use = .claude }, found.step(null));
}

test "setup: one whose sign-in cannot be asked is not taken before one that can" {
    var computer = try StandIn.init();
    defer computer.deinit();
    // Its maker closed it to private accounts in 2026: many are left from before.
    try computer.put(.gemini, .{ .version = "0.41.2" });
    {
        var found = try computer.look();
        defer found.deinit();
        // Alone it is what there is, and nothing promises that it is signed in.
        try expectEqual(setup.Step{ .use = .gemini }, found.step(null));
        var buffer: [128]u8 = undefined;
        try expect(std.mem.find(u8, setup.readyWords(&buffer, .gemini), "is ready") == null);
        try testing.expectEqualStrings("Codex is ready.", setup.readyWords(&buffer, .codex));
    }
    try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    {
        var found = try computer.look();
        defer found.deinit();
        try expectEqual(setup.Step{ .sign_in = .codex }, found.step(null));
        // The person's own pick stands.
        try expectEqual(setup.Step{ .use = .gemini }, found.step(.gemini));
    }
    try computer.signIn(.codex);
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .use = .codex }, found.step(null));
}

test "setup: the project's agent is gone, and the one that works is offered by name" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .instead = .{ .gone = .codex, .provider = .claude } }, found.step(.codex));
}

test "setup: a pick that is signed out is not passed over for another that works" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    try computer.put(.codex, .{ .version = "codex-cli 0.180.0", .signed_in = false });
    var found = try computer.look();
    defer found.deinit();
    try expectEqual(setup.Step{ .sign_in = .codex }, found.step(.codex));
    try expectEqual(setup.Step{ .use = .claude }, found.step(null));
}

test "setup: whatever is found, whoever is asked for, there is a next step with words" {
    // Every condition of the three agents that install here, with each of them picked.
    const conditions = std.enums.values(setup.Condition);
    var computer = try StandIn.init();
    defer computer.deinit();
    var found = try computer.look();
    defer found.deinit();
    for (conditions) |claude| for (conditions) |codex| for (conditions) |antigravity| {
        found.agents[@backingInt(api.Provider.claude)].condition = claude;
        found.agents[@backingInt(api.Provider.codex)].condition = codex;
        found.agents[@backingInt(api.Provider.antigravity)].condition = antigravity;
        for ([_]?api.Provider{ null, .claude, .codex, .antigravity }) |chosen| {
            const step = found.step(chosen);
            switch (step) {
                .use => |provider| try expectEqual(setup.Condition.ready, found.of(provider).condition),
                .instead => |both| {
                    try expectEqual(setup.Condition.ready, found.of(both.provider).condition);
                    try expectEqual(setup.Condition.missing, found.of(both.gone).condition);
                },
                .sign_in => |provider| try expectEqual(setup.Condition.signed_out, found.of(provider).condition),
                .repair => |what| {
                    var buffer: [setup_trouble.max_sentence]u8 = undefined;
                    try expect(setup_trouble.sentence(&buffer, what.trouble, found.about(what.provider)).len > 0);
                    try expect(what.trouble.next(found.about(what.provider)).label().len > 0);
                },
                .choose => try expectEqual(@as(usize, 0), found.working()),
            }
            // Somebody who has one that works never reads a question first.
            if (chosen == null and found.working() > 0) try expect(step == .use);
        }
    };
}

test "setup: a look runs beside the window, and its answer comes once" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    const looker = try setup.Looker.start(testing.allocator, try computer.options(), .{});
    defer looker.destroy();
    for (0..6000) |_| {
        if (looker.poll()) |answer| {
            var found = answer;
            defer found.deinit();
            try expectEqual(setup.Step{ .use = .claude }, found.step(null));
            try expect(looker.poll() == null);
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    return error.NeverAnswered;
}

fn setDate(computer: *StandIn, below: []const u8, seconds: i64) !void {
    var file = try computer.tmp.dir.openFile(io, below, .{ .mode = .read_write });
    defer file.close(io);
    const when: std.Io.Timestamp = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
    try file.setTimestamps(io, .{ .access_timestamp = .{ .new = when }, .modify_timestamp = .{ .new = when } });
}
