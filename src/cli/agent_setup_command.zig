//! **`zigame agent-setup [agent] [action]`** and **`zigame doctor`**: the
//! setup card's own steps in a terminal, behind the same functions and with the same
//! words (`agent/setup.zig`, `agent/maker_install.zig`). Without a word more it only
//! looks. `install` runs the maker's installer, because a person typed so: no agent tool
//! reaches it. Signing in and out and the accounts are `agent_accounts_command.zig`'s.
const std = @import("std");
const account = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const agent_accounts_command = @import("agent_accounts_command.zig");
const args_mod = @import("args.zig");
const api = @import("../agent/api.zig");
const ctrl_c = @import("../util/ctrl_c.zig");
const features = @import("../project/features.zig");
const program_path = @import("../util/program_path.zig");
const maker_install = @import("../agent/maker_install.zig");
const setup = @import("../agent/setup.zig");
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
    var said_ms: i64 = 0;
    const ended = while (true) {
        if (ctrl_c.pressed()) one.cancel();
        if (one.pump()) |ended| break ended;
        const progress = one.progress();
        if (progress.elapsed_ms - said_ms >= say_every_ms) {
            said_ms = progress.elapsed_ms;
            var words: [160]u8 = undefined;
            try out.print("  {s}\n", .{progress.words(&words)});
            try out.flush();
        }
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
    };
    ctrl_c.end();

    var computer = if (around) |where| try setup.look(gpa, io, where) else try lookHere(gpa, io);
    defer computer.deinit();
    var buffer: [setup_trouble.max_sentence]u8 = undefined;
    const agent = computer.of(provider);
    switch (ended) {
        // Stopped in the moment it was done: what is there now is told.
        .failed => |trouble| if (trouble != .cancelled or agent.found.executable == null) {
            var about = computer.about(provider);
            one.tell(&about);
            try setup_report.writeTrouble(out, &buffer, trouble, about);
            // The maker's own words, for whoever can use them.
            var said: [4096]u8 = undefined;
            const words = std.mem.trim(u8, one.lastWords(&said), " \r\n\t");
            if (words.len > 0 and trouble != .cancelled) try out.print("\nIts installer said:\n{s}\n", .{words});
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
