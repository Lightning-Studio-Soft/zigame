//! **`zigame agent-setup [agent | git] [action]`** and **`zigame doctor`**: the
//! setup card's own steps, and the Git card's, in a terminal, behind the same functions and with the same
//! words (`agent/setup.zig`, `agent/maker_install.zig`). Without a word more it only
//! looks. `install` runs the maker's installer, because a person typed so: no agent tool
//! reaches it. Signing in and out and the accounts are `agent_accounts_command.zig`'s.
const std = @import("std");
const account = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const agent_accounts_command = @import("agent_accounts_command.zig");
const args_mod = @import("args.zig");
const api = @import("../agent/api.zig");
const child_run = @import("../util/child_run.zig");
const ctrl_c = @import("../util/ctrl_c.zig");
const features = @import("../project/features.zig");
const git_process = @import("../util/git_process.zig");
const maker_install = @import("../agent/maker_install.zig");
const program_path = @import("../util/program_path.zig");
const setup = @import("../agent/setup.zig");
const setup_git = @import("../agent/setup_git.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const setup_report = @import("../agent/setup_report.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const ThisComputer = @import("../ops/this_computer.zig");

const Allocator = std.mem.Allocator;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

pub const exit_ok: u8 = 0;
/// It did not work, and the reason and the next step are printed.
pub const exit_failure: u8 = 1;

/// `zigame agent-setup …`.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const gpa = init.gpa;
    const provider = invocation.setup_agent;
    if (isAboutGit(invocation)) return git(gpa, init.io, invocation.setup_action != null, .{}, out);
    if (invocation.setup_action) |action| switch (action) {
        .install => return install(gpa, init.io, provider.?, .{}, null, out),
        else => return aboutAccounts(gpa, init.io, action, provider, invocation.setup_words, out),
    };
    var computer = try lookHere(gpa, init.io);
    defer computer.deinit();
    if (invocation.json) {
        try setup_report.writeJson(out, &computer, provider);
        return exit_ok;
    }
    if (provider == null) {
        try setup_report.writeList(out, &computer);
        try out.writeAll("\n");
    }
    try setup_report.writeNext(out, &computer, provider);
    return exit_ok;
}

/// Whether Git's own steps answer. `--json` alone asks for the list, which has Git in it.
pub fn isAboutGit(invocation: Invocation) bool {
    return invocation.setup_git and (invocation.setup_action != null or !invocation.json);
}

/// The look at this computer, with what the person changed about an agent.
fn lookHere(gpa: Allocator, io: std.Io) !setup.Computer {
    var place: accounts.Place = .ofThisComputer(gpa);
    defer place.deinit(gpa);
    var changed = try accounts.usualOnes(gpa, io, place);
    defer changed.release();
    return setup.lookHere(gpa, io, changed);
}

/// Everything about the person's accounts, at this terminal.
fn aboutAccounts(gpa: Allocator, io: std.Io, action: args_mod.SetupAction, provider: ?api.Provider, words: []const []const u8, out: *Writer) !u8 {
    program_path.adoptTerminalPath(gpa, io);
    var environ = try program_path.readEnviron(gpa);
    defer environ.deinit();
    var place: accounts.Place = .ofThisComputer(gpa);
    defer place.deinit(gpa);
    const stdin_file = std.Io.File.stdin();
    // A line holds the longest value there is.
    var line: [account.max_value + 512]u8 = undefined;
    defer std.crypto.secureZero(u8, &line);
    var stdin = stdin_file.readerStreaming(io, &line);
    var around: agent_accounts_command.Around = .{
        .place = place,
        .options = setup.optionsOf(&environ),
        .terminal = .{ .reader = &stdin.interface, .interactive = stdin_file.isTty(io) catch false },
    };
    return agent_accounts_command.run(gpa, io, action, provider, words, &around, out);
}

/// How often a terminal reads how far a download is.
const say_every_ms = 2000;

/// **Install `provider`** as the card's button does, then look whether it is there and
/// starts. Ctrl+C is the card's Cancel: the installer has a process group of its own, and
/// would go on alone. `options` and `around` are a test's: its stand-in installer and its
/// folders.
pub fn install(gpa: Allocator, io: std.Io, provider: api.Provider, options: maker_install.Options, around: ?setup.Options, out: *Writer) !u8 {
    var before = if (around) |where| try setup.look(gpa, io, where) else try lookHere(gpa, io);
    defer before.deinit();
    const is_there = before.of(provider).found.executable != null;
    if (is_there or before.isManaged(provider)) {
        if (is_there) try sayWhere(out, &before, provider, "is here already");
        try setup_report.writeNext(out, &before, provider);
        return if (is_there) exit_ok else exit_failure;
    }
    var line: [320]u8 = undefined;
    try out.print("{s}\n", .{setup_offers.whatIsRun(&line, provider)});
    try out.flush();
    var how = options;
    how.there = before.there(provider);
    ctrl_c.follow();
    defer ctrl_c.end();
    const one = try maker_install.Install.start(gpa, io, provider, how);
    defer one.destroy();
    const ended = try toEnd(io, one, out);

    var computer = if (around) |where| try setup.look(gpa, io, where) else try lookHere(gpa, io);
    defer computer.deinit();
    var buffer: [setup_trouble.max_sentence]u8 = undefined;
    const agent = computer.of(provider);
    switch (ended) {
        // Stopped in the moment it was done: what is there now is told.
        .failed => |trouble| if (trouble != .cancelled or agent.found.executable == null) {
            var about = computer.about(provider);
            one.tell(&about);
            try sayTrouble(one, trouble, about, out);
            return exit_failure;
        },
        .done => {},
    }
    if (agent.condition == .missing) {
        try setup_report.writeTrouble(out, &buffer, .not_found_after, computer.about(provider));
        return exit_failure;
    }
    if (agent.found.executable != null) try sayWhere(out, &computer, provider, "is installed");
    try setup_report.writeNext(out, &computer, provider);
    return if (agent.found.executable != null) exit_ok else exit_failure;
}

/// Say how far `one` is until it ends, each thing once. `ctrl_c` is followed since before
/// it began, and no longer than it runs.
fn toEnd(io: std.Io, one: *maker_install.Install, out: *Writer) !maker_install.Ended {
    defer ctrl_c.end();
    var said_ms: i64 = 0;
    var said_buffer: [160]u8 = undefined;
    var said: []const u8 = "";
    while (true) {
        if (ctrl_c.pressed()) one.cancel();
        if (one.pump()) |ended| return ended;
        const progress = one.progress();
        if (progress.elapsed_ms - said_ms >= say_every_ms) {
            said_ms = progress.elapsed_ms;
            var buffer: [160]u8 = undefined;
            const words = progress.words(&buffer);
            if (!std.mem.eql(u8, words, said)) {
                try out.print("  {s}\n", .{words});
                try out.flush();
                @memcpy(said_buffer[0..words.len], words);
                said = said_buffer[0..words.len];
            }
        }
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    }
}

fn sayTrouble(one: *maker_install.Install, trouble: setup_trouble.Trouble, about: setup_trouble.About, out: *Writer) !void {
    var buffer: [setup_trouble.max_sentence]u8 = undefined;
    try setup_report.writeTrouble(out, &buffer, trouble, about);
    // The maker's own words, for whoever can use them.
    var said: [4096]u8 = undefined;
    const words = std.mem.trim(u8, one.lastWords(&said), " \r\n\t");
    if (words.len > 0 and trouble != .cancelled) try out.print("\nIts installer said:\n{s}\n", .{words});
}

/// What is around `git`: this computer, or a test's stand-in for it.
pub const AroundGit = struct {
    way: setup_git.Way = setup_git.way,
    options: maker_install.Options = .{},
    where: git_process.Where = .{},
    proxy: ?program_path.Proxy = null,
};

/// **Git**, looked for and, with `brings`, brought: what the card about it does
/// (`editor/git_card.zig`).
pub fn git(gpa: Allocator, io: std.Io, brings: bool, around: AroundGit, out: *Writer) !u8 {
    const way = around.way;
    const options = around.options;
    const where = around.where;
    const by_script = try setup.learnHere(gpa, io, around.proxy);
    var brings_new = false;
    if (try git_process.locate(gpa, io, where)) |path| {
        defer gpa.free(path);
        const fault = setup_git.faultOf(gpa, io, path) orelse {
            try out.print("Git is here: {s}\n", .{path});
            return exit_ok;
        };
        var buffer: [setup_git.max_words]u8 = undefined;
        brings_new = setup_git.isOurs(path);
        try out.print("{s}\n  {s}\n", .{ fault.words(&buffer, way, brings_new, "run this again"), path });
        if (!brings_new) return if (brings) exit_failure else exit_ok;
    }
    const typed = if (way == .command) try setup_git.command(gpa, io, where.path) else "";
    if (!brings_new) try out.print("{s}\n", .{setup_git.lost});
    try out.print("{s}\n", .{if (way == .command and typed.len == 0) setup_git.any_manager else setup_git.whatIsRun(way)});
    if (typed.len > 0) try out.print("  {s}\n", .{typed});
    if (!brings) {
        if (way != .command) try out.writeAll("  zigame agent-setup git install\n");
        return exit_ok;
    }
    try out.flush();
    switch (way) {
        // It asks for a password, so it is the person's to type.
        .command => return exit_failure,
        .apple => {
            const refused = setup_git.askApple(gpa, io, options.argv orelse &setup_git.apple_command) catch {
                var buffer: [setup_trouble.max_sentence]u8 = undefined;
                try setup_report.writeTrouble(out, &buffer, .blocked, setup_git.about);
                return exit_failure;
            };
            if (refused) |said| {
                defer gpa.free(said);
                try out.print("{s}\n  {s}\n", .{ setup_git.apple_refused, said });
                return exit_failure;
            }
            try out.writeAll("Apple's window is open: press Install there. zigame finds Git once that is done.\n");
            return exit_ok;
        },
        .install => {},
    }
    ctrl_c.follow();
    defer ctrl_c.end();
    const one = try maker_install.Install.startGit(gpa, io, options);
    defer one.destroy();
    const ended = try toEnd(io, one, out);
    var about = setup_git.about;
    about.proxy_by_script = by_script;
    one.tell(&about);
    switch (ended) {
        .failed => |trouble| {
            try sayTrouble(one, trouble, about, out);
            return exit_failure;
        },
        .done => {},
    }
    const path = try git_process.locate(gpa, io, where) orelse {
        try sayTrouble(one, .not_found_after, about, out);
        return exit_failure;
    };
    defer gpa.free(path);
    try out.print("Git is installed: {s}\nA game that was made without it gets a history with: zigame start-history <folder>\n", .{path});
    return exit_ok;
}

fn sayWhere(out: *Writer, computer: *const setup.Computer, provider: api.Provider, how: []const u8) !void {
    const found = computer.of(provider).found;
    try out.print("{s} {s}: {s}{s}{s}\n", .{ setup_offers.of(provider).name, how, found.executable orelse "", if (found.version != null) ", " else "", found.version orelse "" });
}

/// `zigame doctor`: what this computer has of what zigame can use, and what is lost
/// without the rest.
pub fn doctor(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const gpa = init.gpa;
    var computer = try lookHere(gpa, init.io);
    defer computer.deinit();
    if (invocation.json) {
        try setup_report.writeJson(out, &computer, null);
        return exit_ok;
    }
    const around: ThisComputer = .{ .allocator = gpa, .io = init.io };
    try writeDoctor(gpa, out, &computer, &around);
    return exit_ok;
}

/// `doctor`'s page, from a look at the agents and at the rest.
pub fn writeDoctor(gpa: Allocator, out: *Writer, computer: *const setup.Computer, around: *const ThisComputer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try out.writeAll("What zigame needs\n");
    try setup_report.writeList(out, computer);
    try out.writeAll("\nWhat some features can use\n");
    for ([_]features.Need{ .blender, .ffmpeg }) |need| {
        const found = around.look(arena_state.allocator(), need) orelse continue;
        try out.print("  {s:<16} {s}{s}{s}\n", .{ need.title(), if (found.is_here) "ready" else "not installed", if (found.which.len > 0) ", " else "", found.which });
    }
    try out.writeAll("\n");
    try setup_report.writeNext(out, computer, null);
}

test {
    _ = @import("agent_setup_command_tests.zig");
}
