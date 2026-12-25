//! **Every coding agent is started from here**: a turn, a lane's session, "are you signed
//! in", its version, its models, signing in and out. What the program is given is made in
//! one place, so a set-up of the person's own (`account.zig`) holds for all of them, and
//! none is asked about one account while another answers (`launch_scan_tests.zig` reads
//! the sources for a start that goes around this file).
//!
//! What a program's environment is, the later over the earlier:
//!
//! 1. this computer's (`program_path.readEnviron`: with the PATH a new terminal has),
//! 2. less what another coding agent left there for its own children (`outer_session`):
//!    zigame started from inside one is nobody's session,
//! 3. zigame's name, where the program asks who started it,
//! 4. the set-up's folder (`account.folderVariable`), less what of this computer's would pay
//!    in place of its own sign-in or key (`account.payers`),
//! 5. the set-up's variables, whatever their case on Windows,
//! 6. what this one start needs (`Environ.put`: a lane's token).
//!
//! `HOME` is never changed: a Mac's keychain hangs on it.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const secret_words = @import("../util/secret_words.zig");

const Account = account_mod.Account;
const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Variable = account_mod.Variable;

const is_windows = builtin.os.tag == .windows;
const log = @import("../util/log.zig").scoped(.agent);

/// The variable of the home folder on this system.
pub const home_variable = if (is_windows) "USERPROFILE" else "HOME";

/// **What an outer session of a coding agent tells its children**: that they are its, by
/// which socket and token they reach it, which program it is. A child of ours that reads
/// one would act as part of that session.
pub const outer_session = [_][]const u8{
    "CLAUDECODE",
    "CLAUDE_CODE_SSE_PORT",
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_EXECPATH",
    "CLAUDE_CODE_DESKTOP_APP_VERSION",
    // A program that keeps Claude Code for its own people chooses who pays with this.
    "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST",
    "CLAUDE_AGENT_SDK_VERSION",
    "CLAUDE_EFFORT",
    "CLAUDE_PID",
    "AI_AGENT",
    "CODEX_THREAD_ID",
    "CODEX_INTERNAL_ORIGINATOR_OVERRIDE",
};

/// The same, by how they begin: each has more of them than one version names.
const outer_session_starts = [_][]const u8{
    "CLAUDE_CODE_SESSION_",
    "CLAUDE_CODE_HOST_",
    "CLAUDE_CODE_CHILD_",
    "CLAUDE_CODE_MESSAGING_",
};

fn isOuterSession(name: []const u8) bool {
    for (outer_session) |known| if (account_mod.sameVariable(name, known)) return true;
    for (outer_session_starts) |start_of| {
        if (if (is_windows) std.ascii.startsWithIgnoreCase(name, start_of) else std.mem.startsWith(u8, name, start_of)) return true;
    }
    return false;
}

/// Where Claude Code reads who started it; the others are told in their protocol.
const entrypoint_variable = "CLAUDE_CODE_ENTRYPOINT";
const our_name = "zigame";

// ─── A set-up in use ─────────────────────────────────────────────────────────

/// **A set-up as programs are started with it**: a copy nobody changes, with its secrets,
/// its `~` filled in. Held by everything that may start one (a lane's session lives on
/// other threads); the last to let go wipes the secrets.
pub const SetUp = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    holders: std.atomic.Value(u32) = .init(1),
    account: Account,

    /// A copy of `account`. Its secret values are hidden in every text from now on
    /// (`secret_words`).
    pub fn make(allocator: Allocator, account: Account, home: ?[]const u8) Allocator.Error!*SetUp {
        const self = try allocator.create(SetUp);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .arena = .init(allocator), .account = .{ .agent = account.agent } };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const variables = try arena.alloc(Variable, account.variables.len);
        for (account.variables, variables) |given, *kept| kept.* = .{
            .name = try arena.dupe(u8, given.name),
            .value = try arena.dupe(u8, given.value),
            .secret = given.secret,
        };
        self.account = .{
            .id = try arena.dupe(u8, account.id),
            .agent = account.agent,
            .name = try arena.dupe(u8, account.name),
            .program = try account_mod.expand(arena, account.program, home),
            .folder = try account_mod.expand(arena, account.folder, home),
            .arguments = try dupeAll(arena, account.arguments),
            .variables = variables,
            .models = try dupeAll(arena, account.models),
        };
        var hidden: usize = 0;
        errdefer for (variables[0..hidden]) |variable| if (variable.secret) secret_words.letGo(variable.value);
        for (variables) |variable| {
            if (variable.secret) try secret_words.hold(variable.value);
            hidden += 1;
        }
        return self;
    }

    /// One more holds it.
    pub fn retain(self: *SetUp) *SetUp {
        _ = self.holders.fetchAdd(1, .monotonic);
        return self;
    }

    /// One holds it no longer.
    pub fn release(self: *SetUp) void {
        if (self.holders.fetchSub(1, .acq_rel) > 1) return;
        for (self.account.variables) |variable| if (variable.secret) {
            secret_words.letGo(variable.value);
            // Ours alone: `make` copied it.
            std.crypto.secureZero(u8, @constCast(variable.value));
        };
        self.arena.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

/// **The set-up in use of each agent**; null is the agent as it is found.
pub const InUse = struct {
    all: [std.enums.values(api.Provider).len]?*SetUp = @splat(null),

    pub fn of(self: InUse, provider: api.Provider) ?*SetUp {
        return self.all[@backingInt(provider)];
    }

    /// `set_up`, held for this from here on, in place of the one before.
    pub fn put(self: *InUse, provider: api.Provider, set_up: ?*SetUp) void {
        const slot = &self.all[@backingInt(provider)];
        if (slot.*) |before| before.release();
        slot.* = set_up;
    }

    /// The same, held once more: the caller's to `release`.
    pub fn retain(self: InUse) InUse {
        for (self.all) |one| if (one) |set_up| {
            _ = set_up.retain();
        };
        return self;
    }

    pub fn release(self: *InUse) void {
        for (&self.all) |*slot| {
            if (slot.*) |set_up| set_up.release();
            slot.* = null;
        }
    }
};

/// **Whether a program that runs with `left` would run the same with `right`** (null: the
/// agent as it is found). A name and a list of models start nothing.
pub fn startsTheSame(left: ?*const SetUp, right: ?*const SetUp) bool {
    const none: Account = .{ .agent = .claude };
    const one = if (left) |set_up| set_up.account else none;
    const other = if (right) |set_up| set_up.account else none;
    if (!std.mem.eql(u8, one.program, other.program) or !std.mem.eql(u8, one.folder, other.folder)) return false;
    if (one.arguments.len != other.arguments.len or one.variables.len != other.variables.len) return false;
    for (one.arguments, other.arguments) |argument, theirs| if (!std.mem.eql(u8, argument, theirs)) return false;
    for (one.variables, other.variables) |variable, theirs| {
        if (!std.mem.eql(u8, variable.name, theirs.name) or !std.mem.eql(u8, variable.value, theirs.value)) return false;
    }
    return true;
}

fn dupeAll(arena: Allocator, texts: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, texts.len);
    for (texts, out) |text, *copy| copy.* = try arena.dupe(u8, text);
    return out;
}

/// What a session's program is started with after zigame's own arguments: the person's,
/// then `ours`, which win where a program takes the last. A question ("are you signed
/// in") takes none.
pub fn sessionArguments(arena: Allocator, set_up: ?*const SetUp, ours: []const []const u8) Allocator.Error![]const []const u8 {
    const theirs = if (set_up) |one| one.account.arguments else return ours;
    if (theirs.len == 0) return ours;
    return std.mem.concat(arena, []const u8, &.{ theirs, ours });
}

// ─── The environment ─────────────────────────────────────────────────────────

/// **What a program is given.** Only `environ` makes one, and nothing starts an agent
/// without one.
pub const Environ = struct {
    map: Map,
    /// The set-up's own folder, made when it is not there: Codex refuses to start
    /// without. In `map`.
    folder: ?[]const u8 = null,

    pub fn deinit(self: *Environ) void {
        // A key may be among them, and freed memory stays readable. They are the map's own.
        for (self.map.values()) |value| std.crypto.secureZero(u8, @constCast(value));
        self.map.deinit();
    }

    /// Something this one start needs.
    pub fn put(self: *Environ, name: []const u8, value: []const u8) Allocator.Error!void {
        return self.map.put(name, value);
    }

    /// Makes the set-up's folder, for whoever starts the program some other way than
    /// below (`console_process.zig`, for a sign-in).
    pub fn makeFolder(self: *const Environ, io: std.Io) void {
        const folder = self.folder orelse return;
        std.Io.Dir.cwd().createDirPath(io, folder) catch |err| log.warn("the agent's own folder was not made ({s}); it says so itself", .{@errorName(err)});
    }
};

/// **The environment an agent of `set_up` gets** (null: the usual one). `inherited` is a
/// test's stand-in for this computer's. The caller's to `deinit`.
pub fn environ(allocator: Allocator, inherited: ?*const Map, set_up: ?*const SetUp) Allocator.Error!Environ {
    var map = if (inherited) |given| try given.clone(allocator) else try ofThisComputer(allocator);
    errdefer map.deinit();
    var index: usize = map.count();
    while (index > 0) {
        index -= 1;
        const name = map.keys()[index];
        if (isOuterSession(name)) _ = map.swapRemove(name);
    }
    if (is_windows) try map.put(program_path.no_cwd_variable, "1");
    try map.put(entrypoint_variable, our_name);
    const one = set_up orelse {
        try program_path.addLearned(&map);
        return .{ .map = map };
    };
    var folder: ?[]const u8 = null;
    if (one.account.folder.len > 0) if (account_mod.folderVariable(one.account.agent)) |name| {
        try map.put(name, one.account.folder);
        folder = map.get(name);
    };
    // The usual one, elsewhere, is still the one this computer's variables speak of.
    if (!one.account.isUsual() and (folder != null or account_mod.bringsPayer(one.account))) for (account_mod.payers(one.account.agent)) |payer| {
        _ = map.swapRemove(payer);
    };
    for (one.account.variables) |variable| try map.put(variable.name, variable.value);
    // The system's proxy after the account's own: that stands, and a gateway it names may be
    // one that goes past the proxy.
    try program_path.addLearnedFor(&map, one.account.arguments);
    for (one.account.variables) |variable| if (std.ascii.eqlIgnoreCase(variable.name, "PATH")) try map.put(variable.name, variable.value);
    return .{ .map = map, .folder = folder };
}

/// This computer's environment, however this build can reach it, without what was learned
/// since zigame started.
fn ofThisComputer(allocator: Allocator) Allocator.Error!Map {
    if (is_windows or builtin.link_libc) return program_path.ownEnviron(allocator) catch error.OutOfMemory;
    // Without libc only what `start.zig` was handed is there, which a child would have
    // inherited.
    const process_io = std.Options.debug_threaded_io orelse {
        return .init(allocator);
    };
    return process_io.environ.process_environ.createMap(allocator) catch error.OutOfMemory;
}

/// **The folder an agent of `set_up` works in**, in `arena`: its own, else the one this
/// computer's variable names, else the usual one under the home folder. Two set-ups with
/// one folder share their sign-in and their conversations. Null without a home folder.
pub fn folderOf(arena: Allocator, provider: api.Provider, set_up: ?*const SetUp, computer: *const Map) Allocator.Error!?[]const u8 {
    // A copy: a caller asks before it changes the account, and compares after.
    if (set_up) |one| if (one.account.folder.len > 0) return try arena.dupe(u8, one.account.folder);
    if (account_mod.folderVariable(provider)) |name| if (computer.get(name)) |folder| if (folder.len > 0) return try arena.dupe(u8, folder);
    const home = computer.get(home_variable) orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(arena, &.{ home, account_mod.usualFolder(provider) });
}

// ─── The starts ──────────────────────────────────────────────────────────────

/// `child_run.start` with what `given` holds: a program that stays (a session, a turn).
pub fn start(io: std.Io, given: *const Environ, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    given.makeFolder(io);
    var with = options;
    with.environ_map = &given.map;
    return child_run.start(io, with);
}

/// `child_run.spawn` with it: a program that is talked to and then ended.
pub fn spawn(io: std.Io, given: *const Environ, options: std.process.SpawnOptions) std.process.SpawnError!child_run.Started {
    given.makeFolder(io);
    var with = options;
    with.environ_map = &given.map;
    return child_run.spawn(io, with);
}

/// `child_run.run` with it: a program that answers and ends.
pub fn run(allocator: Allocator, io: std.Io, given: *const Environ, options: std.process.RunOptions) std.process.RunError!std.process.RunResult {
    given.makeFolder(io);
    var with = options;
    with.environ_map = &given.map;
    return child_run.run(allocator, io, with);
}

test {
    _ = @import("launch_scan_tests.zig");
    _ = @import("launch_tests.zig");
    _ = @import("start_line_tests.zig");
}
