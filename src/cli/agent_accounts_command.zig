//! **The person's accounts in a terminal**: `zigame agent-setup accounts` and, for one
//! agent, `sign-in`, `sign-out`, `add`, `change`, `remove` and `use` (`agent/accounts.zig`,
//! `agent/ways.zig`), behind the same functions as Settings and the setup card.
//!
//! - A secret is asked for, never taken from the command line, and never printed: a variable
//!   is named, and "set".
//! - What changes an account wants a person at a terminal. An agent that runs commands may
//!   read which accounts there are, and no more.
const std = @import("std");
const account_look = @import("../agent/account_look.zig");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const api = @import("../agent/api.zig");
const discover = @import("../agent/discover.zig");
const launch = @import("../agent/launch.zig");
const setup = @import("../agent/setup.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const setup_report = @import("../agent/setup_report.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const ways = @import("../agent/ways.zig");
const words_mod = @import("agent_setup_words.zig");
const shell_word = @import("../util/shell_word.zig");
const tripo_command = @import("tripo_command.zig");
const Project = @import("../project/project.zig").Project;

const Account = account_mod.Account;
const Allocator = std.mem.Allocator;
const Provider = api.Provider;
const Words = words_mod.Words;
const Writer = std.Io.Writer;

pub const Terminal = tripo_command.Terminal;

const exit_ok: u8 = 0;
const exit_failure: u8 = 1;

/// What is around the command: this computer, or a test's stand-in for it.
pub const Around = struct {
    place: accounts.Place,
    options: setup.Options,
    terminal: Terminal,
    /// Where a program that is run writes and reads: a test's own are nobody else's.
    output: std.process.SpawnOptions.StdIo = .inherit,
    input: std.process.SpawnOptions.StdIo = .inherit,
};

const Run = struct {
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    around: *Around,
    book: *const accounts.Book,
    words: Words,
    out: *Writer,

    /// One sentence, and that it did not work.
    fn no(self: *Run, comptime format: []const u8, args: anytype) !u8 {
        try self.out.print("zigame: " ++ format ++ "\n", args);
        return exit_failure;
    }
};

/// `zigame agent-setup [agent] <action> <words…>`.
pub fn run(gpa: Allocator, io: std.Io, action: words_mod.Action, chosen: ?Provider, given: []const []const u8, around: *Around, out: *Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var book = try accounts.read(gpa, io, around.place);
    defer book.deinit();
    var one: Run = .{ .gpa = gpa, .arena = arena, .io = io, .around = around, .book = &book, .words = .{}, .out = out };
    one.words = switch (try words_mod.read(arena, action, given)) {
        .words => |words| words,
        .wrong => |why| return one.no("{s}", .{why}),
    };
    if (book.condition != .fine) return one.no("{s}", .{book.condition.sentence()});
    if (action == .accounts) return list(&one);
    const provider = chosen orelse return one.no("Name the agent first: zigame agent-setup claude {f}", .{shell_word.of(@tagName(action))});
    switch (action) {
        .install, .accounts => unreachable,
        .@"sign-in" => return signIn(&one, provider),
        .@"sign-out", .add, .change, .remove, .use => if (!around.terminal.interactive) return one.no("An account is yours alone to change: run this in a terminal yourself.", .{}),
    }
    return switch (action) {
        .@"sign-out" => signOut(&one, provider),
        .add => add(&one, provider),
        .change => change(&one, provider),
        .remove => remove(&one, provider),
        .use => use(&one, provider),
        .install, .accounts, .@"sign-in" => unreachable,
    };
}

// ─── Which account ───────────────────────────────────────────────────────────

/// The account a command is about.
const Meant = struct {
    /// Null: the agent as it is found, and nothing changed about it.
    entry: ?accounts.Entry,
    id: []const u8,
    name: []const u8,
};

/// The one `--account` names, or the usual one; null after saying that there is none.
fn meant(self: *Run, provider: Provider) !?Meant {
    const usual_name = setup_offers.of(provider).name;
    const usual = self.book.usual(provider);
    const usual_shown = if (usual) |entry| (if (entry.account.name.len > 0) entry.account.name else usual_name) else usual_name;
    const usual_one: Meant = .{ .entry = usual, .id = @tagName(provider), .name = usual_shown };
    const said = self.words.account orelse return usual_one;
    for ([_][]const u8{ usual_shown, usual_name, @tagName(provider) }) |name| if (std.ascii.eqlIgnoreCase(said, name)) return usual_one;
    for (self.book.entries) |entry| {
        if (entry.account.agent != provider or entry.account.isUsual()) continue;
        if (std.ascii.eqlIgnoreCase(said, entry.account.name)) return .{ .entry = entry, .id = entry.account.id, .name = entry.account.name };
    }
    try self.out.print("zigame: {s} has no account \"{s}\" here. It has: {s}", .{ usual_name, said, usual_shown });
    for (self.book.entries) |entry| if (entry.account.agent == provider and !entry.account.isUsual()) try self.out.print(", {s}", .{entry.account.name});
    try self.out.writeAll(".\n");
    return null;
}

/// Its set-up, the caller's to `release`; `stopped` after saying what is wrong with it.
fn setUpOf(self: *Run, one: Meant) !union(enum) { ready: ?*launch.SetUp, stopped } {
    const entry = one.entry orelse return .{ .ready = null };
    switch (try accounts.ready(self.gpa, self.io, self.around.place, entry)) {
        .set_up => |set_up| return .{ .ready = set_up },
        .problem => |problem| {
            var buffer: [account_mod.max_sentence]u8 = undefined;
            _ = try self.no("{s} can't start. {s}", .{ one.name, problem.sentence(&buffer) });
            return .stopped;
        },
    }
}

// ─── The list ────────────────────────────────────────────────────────────────

fn list(self: *Run) !u8 {
    var found = try account_look.look(self.gpa, self.io, self.around.options, self.around.place);
    defer found.deinit();
    if (self.words.json) try writeJson(self.out, found.all) else try writeAll(self.out, found.all);
    return exit_ok;
}

fn writeAll(out: *Writer, all: []const account_look.Standing) !void {
    var before: ?Provider = null;
    for (all) |one| {
        if (before != one.provider) try out.print("{s}{s}\n", .{ if (before == null) "" else "\n", setup_offers.of(one.provider).name });
        before = one.provider;
        try out.print("  {s:<18} {s}", .{ one.name, one.words() });
        if (one.version) |version| try out.print(", {s}", .{version});
        if (one.path) |path| try out.print(" ({s})", .{path});
        try out.writeAll("\n");
        const account = one.account orelse continue;
        if (account.folder.len > 0) try out.print("    config folder: {s}\n", .{account.folder});
        if (account.arguments.len > 0) try out.print("    launch arguments: {d}\n", .{account.arguments.len});
        if (account.variables.len > 0) {
            try out.writeAll("    variables:");
            // Their names alone: a gateway's address may hold a token too.
            for (account.variables, 0..) |variable, index| try out.print("{s} {s} (set)", .{ if (index > 0) "," else "", variable.name });
            try out.writeAll("\n");
        }
        if (account.models.len > 0) {
            try out.writeAll("    models:");
            for (account.models, 0..) |model, index| try out.print("{s} {s}", .{ if (index > 0) "," else "", model });
            try out.writeAll("\n");
        }
    }
}

fn writeJson(out: *Writer, all: []const account_look.Standing) !void {
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("accounts");
    try json.beginArray();
    for (all) |one| {
        try json.beginObject();
        try json.objectField("agent");
        try json.write(setup_report.word(one.provider));
        try json.objectField("name");
        try json.write(one.name);
        try json.objectField("as_found");
        try json.write(one.isUsual());
        try json.objectField("state");
        try json.write(one.words());
        try json.objectField("path");
        try json.write(one.path);
        try json.objectField("version");
        try json.write(one.version);
        try json.objectField("folder");
        try json.write(if (one.account) |account| (if (account.folder.len > 0) account.folder else null) else null);
        try json.objectField("variables");
        try json.beginArray();
        if (one.account) |account| for (account.variables) |variable| try json.write(variable.name);
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try out.writeAll("\n");
}

// ─── Signing in and out ──────────────────────────────────────────────────────

/// Whether `one` has the folder of an account before it, and so no sign-in of its own:
/// `action` would be the other's. True after saying so.
fn isAnothers(self: *Run, provider: Provider, one: Meant, action: words_mod.Action) !bool {
    const other = try self.book.sharesWith(self.arena, provider, one.id, self.around.place.home, account_look.movedFolder(self.around.options, provider)) orelse return false;
    const name = if (self.book.find(other)) |entry| entry.account.name else "";
    try self.out.print("zigame: {s} has no sign-in of its own: it has the folder of {s}. For that one:\n  zigame agent-setup {f} {t}", .{ one.name, if (name.len > 0) name else setup_offers.of(provider).name, shell_word.of(setup_report.word(provider)), action });
    if (!account_mod.isUsualId(provider, other)) try self.out.print(" --account {f}", .{shell_word.of(name)});
    try self.out.writeAll("\n");
    return true;
}

fn signIn(self: *Run, provider: Provider) !u8 {
    const one = try meant(self, provider) orelse return exit_failure;
    if (try isAnothers(self, provider, one, .@"sign-in")) return exit_failure;
    const set_up = switch (try setUpOf(self, one)) {
        .ready => |set_up| set_up,
        .stopped => return exit_failure,
    };
    defer if (set_up) |held| held.release();
    var agent = try setup.lookAt(self.gpa, self.io, self.around.options, provider, set_up);
    defer setup.Computer.freeAgent(self.gpa, &agent);
    const executable = agent.found.executable orelse return notReady(self, provider, one, agent.condition);
    var key: ?[]u8 = null;
    defer if (key) |secret| wipe(self.gpa, secret);
    const args: []const []const u8 = if (self.words.way) |id| blk: {
        const way = ways.find(provider, id) orelse {
            try self.out.print("zigame: {s} has no way in called \"{s}\". It has:\n", .{ setup_offers.of(provider).name, id });
            try writeWays(self.out, provider);
            return exit_failure;
        };
        if (way.needs.len > 0) {
            const help = try ways.askHelp(self.gpa, self.io, provider, executable, set_up);
            defer self.gpa.free(help);
            if (!ways.isTaken(way, help)) return self.no("The {s} on this computer does not know that way. A newer one may: zigame agent-setup {f}", .{ setup_offers.of(provider).name, shell_word.of(setup_report.word(provider)) });
        }
        switch (way.how) {
            .browser, .device => |args| break :blk args,
            .key => |asked| {
                key = try askSecret(self, asked.label) orelse return exit_failure;
                break :blk asked.args;
            },
            .account => |form| {
                try writeForm(self, provider, way, form);
                return exit_ok;
            },
            .outside => {
                try self.out.print("{s}\n", .{way.about});
                return exit_ok;
            },
        }
    } else ways.plainSignIn(provider) orelse {
        try self.out.print("{s}\n", .{ways.of(provider)[0].about});
        return exit_ok;
    };
    const well = runHere(self, executable, set_up, args, key) catch false;
    if (!well or discover.checkSignedIn(self.gpa, self.io, executable, provider, set_up) == .signed_out) {
        var buffer: [setup_trouble.max_sentence]u8 = undefined;
        try setup_report.writeTrouble(self.out, &buffer, .sign_in_ended, setup.aboutOffer(provider));
        return exit_failure;
    }
    try self.out.print("{s} is ready.\n", .{one.name});
    return exit_ok;
}

fn signOut(self: *Run, provider: Provider) !u8 {
    const one = try meant(self, provider) orelse return exit_failure;
    if (try isAnothers(self, provider, one, .@"sign-out")) return exit_failure;
    const args = ways.signOut(provider) orelse {
        try self.out.print("{s}\n", .{ways.gemini_sign_out});
        return exit_ok;
    };
    const set_up = switch (try setUpOf(self, one)) {
        .ready => |set_up| set_up,
        .stopped => return exit_failure,
    };
    defer if (set_up) |held| held.release();
    var agent = try setup.lookAt(self.gpa, self.io, self.around.options, provider, set_up);
    defer setup.Computer.freeAgent(self.gpa, &agent);
    const executable = agent.found.executable orelse return notReady(self, provider, one, agent.condition);
    _ = runHere(self, executable, set_up, args, null) catch false;
    // Asked, not believed: a key in a variable, or a rule of the company's, stays.
    if (discover.checkSignedIn(self.gpa, self.io, executable, provider, set_up) == .signed_in) {
        return self.no("{s} is still signed in. {s}", .{ one.name, ways.stillSignedIn(set_up) });
    }
    try self.out.print("{s} is signed out.\n", .{one.name});
    return exit_ok;
}

fn notReady(self: *Run, provider: Provider, one: Meant, condition: setup.Condition) !u8 {
    return self.no("{s}: {s}. What to do about it: zigame agent-setup {f}", .{ one.name, condition.words(), shell_word.of(setup_report.word(provider)) });
}

/// Run the agent's program in this terminal. Whether it ended well.
fn runHere(self: *Run, executable: []const u8, set_up: ?*const launch.SetUp, args: []const []const u8, key: ?[]const u8) !bool {
    const argv = try std.mem.concat(self.arena, []const u8, &.{ &.{executable}, args });
    try self.out.flush();
    // It talks to its maker, as the card's does: by the same proxy.
    _ = try setup.learnHere(self.gpa, self.io, self.around.options.proxy);
    var environ = try launch.environ(self.gpa, null, set_up);
    defer environ.deinit();
    var child = try launch.spawn(self.io, &environ, .{
        .argv = argv,
        .stdin = if (key == null) self.around.input else .pipe,
        .stdout = self.around.output,
        .stderr = self.around.output,
    });
    if (key) |secret| {
        const stdin = child.child.stdin.?;
        child.child.stdin = null;
        defer stdin.close(self.io);
        // Nothing of it stays in a buffer.
        var writer = stdin.writerStreaming(self.io, &.{});
        writer.interface.writeAll(secret) catch {}; // it ended early, and its end says so
        writer.interface.writeAll("\n") catch {};
    }
    return (try child.wait(self.io)).success();
}

/// The ways in, a line each, with the word `--way` takes.
pub fn writeWays(out: *Writer, provider: Provider) Writer.Error!void {
    for (ways.of(provider)) |way| try out.print("  --way {s:<10} {s}: {s}\n", .{ way.id, way.name, way.about });
}

/// What to type for a way that is an account of its own.
fn writeForm(self: *Run, provider: Provider, way: *const ways.Way, form: ways.How.Form) !void {
    const out = self.out;
    try out.print("{s} is an account of its own, beside the one you have. Type this, with your own values:\n  zigame agent-setup {f} add --name {f}", .{ way.name, shell_word.of(setup_report.word(provider)), shell_word.of(way.name) });
    for (form.variables) |variable| if (variable.secret) try out.print(" --secret {f}", .{shell_word.of(variable.name)}) else try out.print(" --variable {f}={f}", .{ shell_word.of(variable.name), shell_word.of(variable.value) });
    if (form.arguments.len > 0) try out.print(" --arguments {f}", .{shell_word.of(try account_mod.joinArguments(self.arena, form.arguments))});
    try out.writeAll("\n");
    if (form.besides.len > 0) try out.print("{s}\n", .{form.besides});
}

// ─── Changing ────────────────────────────────────────────────────────────────

fn add(self: *Run, provider: Provider) !u8 {
    if (self.words.name == null) return self.no("Give it a name you will know it by: zigame agent-setup {f} add --name Work", .{shell_word.of(setup_report.word(provider))});
    return keep(self, provider, .{ .agent = provider }, "is set up");
}

fn change(self: *Run, provider: Provider) !u8 {
    const one = try meant(self, provider) orelse return exit_failure;
    const base: Account = if (one.entry) |entry| entry.account else .{ .id = one.id, .agent = provider };
    return keep(self, provider, base, "is changed");
}

fn keep(self: *Run, provider: Provider, base: Account, done: []const u8) !u8 {
    var buffer: [account_mod.max_sentence]u8 = undefined;
    const account = try words_mod.accountFrom(self.arena, base, self.words) orelse {
        const problem: account_mod.Problem = .argument_open_quote;
        return self.no("{s}", .{problem.sentence(&buffer)});
    };
    // Every field before the first question.
    if (account_mod.checkFilledIn(account)) |problem| return self.no("{s}", .{problem.sentence(&buffer)});
    for (self.words.variables) |given| if (given.value != null and account_mod.looksSecret(given.name)) {
        return self.no("{s} looks like a secret. Give it as --secret {s}: zigame asks for its value and hides it.", .{ given.name, given.name });
    };
    const variables = try self.arena.dupe(account_mod.Variable, account.variables);
    defer for (variables) |variable| if (variable.secret and variable.value.len > 0) std.crypto.secureZero(u8, @constCast(variable.value));
    for (self.words.variables) |given| if (given.value == null) {
        const value = try askSecret(self, given.name) orelse return exit_failure;
        defer wipe(self.gpa, value);
        for (variables) |*variable| if (std.mem.eql(u8, variable.name, given.name)) {
            variable.value = try self.arena.dupe(u8, value);
        };
    };
    var whole = account;
    whole.variables = variables;
    const saved = accounts.save(self.gpa, self.io, self.around.place, whole) catch |err| return self.no("{s}", .{accounts.sentenceOf(err, self.book.condition)});
    switch (saved) {
        .problem => |problem| return self.no("{s}", .{problem.sentence(&buffer)}),
        .done => |id| self.gpa.free(id),
    }
    const name = if (whole.name.len > 0) whole.name else setup_offers.of(provider).name;
    try self.out.print("{s} {s}. ", .{ name, done });
    for (whole.variables) |variable| if (account_mod.isTooShortToHide(variable)) try self.out.print("The value of {s} is too short for zigame to hide it in what an agent prints. ", .{variable.name});
    // Without a folder it has no sign-in of its own: what it was made for is in its variables.
    const no_sign_in = account_mod.bringsSignIn(whole) or (!whole.isUsual() and whole.folder.len == 0);
    if (no_sign_in) try self.out.writeAll("Pick it in the chat, on the model's name.\n") else try self.out.print("Sign in to it with:\n  zigame agent-setup {f} sign-in --account {f}\n", .{ shell_word.of(setup_report.word(provider)), shell_word.of(name) });
    return exit_ok;
}

fn remove(self: *Run, provider: Provider) !u8 {
    if (self.words.account == null) return self.no("Say which one: zigame agent-setup {f} remove --account Work", .{shell_word.of(setup_report.word(provider))});
    const one = try meant(self, provider) orelse return exit_failure;
    const entry = one.entry orelse return self.no("{s} is as it is found on this computer: there is nothing to remove.", .{one.name});
    accounts.remove(self.gpa, self.io, self.around.place, one.id) catch |err| return self.no("{s}", .{accounts.sentenceOf(err, self.book.condition)});
    if (entry.account.isUsual()) {
        try self.out.print("{s} is as it is found on this computer again.\n", .{setup_offers.of(provider).name});
    } else {
        try self.out.print("{s} is no longer set up in zigame, and its secrets are gone.", .{one.name});
        if (entry.account.folder.len > 0) try self.out.print(" Its folder {s} is left as it is.", .{entry.account.folder});
        try self.out.writeAll("\n");
    }
    return exit_ok;
}

fn use(self: *Run, provider: Provider) !u8 {
    if (self.words.account == null) return self.no("Say which one: zigame agent-setup {f} use --account Work --project my-game", .{shell_word.of(setup_report.word(provider))});
    const one = try meant(self, provider) orelse return exit_failure;
    const folder = self.words.project orelse ".";
    var project = Project.open(self.gpa, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.no("{s} is not a zigame project.", .{folder}),
    };
    defer project.deinit();
    accounts.choose(self.gpa, self.io, self.around.place, project.root, provider, one.id) catch |err| return self.no("{s}", .{accounts.sentenceOf(err, self.book.condition)});
    try self.out.print("{s} uses {s} for {s} from the next time it is opened.\n", .{ project.manifest().name, one.name, setup_offers.of(provider).name });
    return exit_ok;
}

/// Ask for a secret at the terminal; null after saying that none came. The caller's to
/// `wipe`.
fn askSecret(self: *Run, label: []const u8) !?[]u8 {
    const terminal = &self.around.terminal;
    if (!terminal.interactive) {
        _ = try self.no("{s} is asked for in a terminal, so it never sits in a script or a shell's history: run this in one.", .{label});
        return null;
    }
    const before = tripo_command.hideTyping();
    defer if (before) |settings| tripo_command.showTyping(settings);
    try self.out.print("{s}, then Enter. {s}: ", .{ label, if (before != null) "It is not shown" else "It shows as you paste, so clear the screen after" });
    try self.out.flush();
    const line = terminal.reader.takeDelimiter('\n') catch null;
    try self.out.writeAll("\n");
    const typed = line orelse "";
    defer std.crypto.secureZero(u8, @constCast(typed));
    const value = std.mem.trim(u8, typed, " \t\r\n");
    if (value.len == 0) {
        _ = try self.no("Nothing was typed, so nothing was changed.", .{});
        return null;
    }
    return try self.gpa.dupe(u8, value);
}

fn wipe(gpa: Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

test {
    _ = @import("agent_accounts_command_tests.zig");
}
