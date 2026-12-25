//! **What a person still has to do before an agent answers**: one look at the
//! computer (`look`), one next step (`Computer.step`), and the words for both. The
//! card in the chat, `zigame agent-setup` and `zigame doctor` all ask here, so they
//! never tell a person two things.
//!
//! A look starts the CLIs it finds (`--version`, their own sign-in status), which
//! takes from a tenth of a second to many when a virus scanner reads a new program:
//! the editor looks on a thread (`Looker`), never in a frame. It asks nothing of the
//! network and nothing of a model.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const discover = @import("discover.zig");
const installed_by = @import("installed_by.zig");
const launch = @import("launch.zig");
const maker_install = @import("maker_install.zig");
const setup_git = @import("setup_git.zig");
const setup_offers = @import("setup_offers.zig");
const setup_trouble = @import("setup_trouble.zig");
const blocking_io = @import("../util/blocking_io.zig");
const git_process = @import("../util/git_process.zig");
const program_path = @import("../util/program_path.zig");
const system_proxy = @import("../util/system_proxy.zig");

const Allocator = std.mem.Allocator;
const provider_count = std.enums.values(api.Provider).len;

/// How one agent stands.
pub const Condition = enum {
    /// Not on this computer.
    missing,
    /// There, and it does not start.
    does_not_start,
    /// There, and it starts and never answers.
    no_answer,
    /// There, and too old for the editor.
    too_old,
    /// There, and it knows no account.
    signed_out,
    /// It works (or its sign-in cannot be asked: its first turn says so then).
    ready,

    /// In a few words, for a list.
    pub fn words(self: Condition) []const u8 {
        return switch (self) {
            .missing => "not installed",
            .does_not_start => "does not start",
            .no_answer => "does not answer",
            .too_old => "too old",
            .signed_out => "not signed in",
            .ready => "ready",
        };
    }
};

/// One agent on this computer.
pub const Agent = struct {
    found: api.Discovery,
    condition: Condition,
    /// Who brought the program that is there.
    by: installed_by.Manager = .maker,
    /// The command that updates it that way, owned; null where the maker's installer does.
    command: ?[]const u8 = null,
    /// When its own files were last written, in seconds since 1970: who has worked with
    /// two of them most likely wants the one used last.
    used_s: i64 = 0,
};

/// Where Git is.
pub const Git = enum {
    here,
    missing,
    /// A Mac's stand-in, which only opens Apple's window that offers its developer tools.
    apple_offers,
    /// It is here, and ends without its version (`setup_git.Fault`).
    does_not_start,

    /// Whether it can be used.
    pub fn works(self: Git) bool {
        return self == .here;
    }

    /// What is lost without it, and how it comes.
    pub fn words(self: Git) []const u8 {
        return switch (self) {
            .here => "Git is here.",
            .missing, .apple_offers => setup_git.lost,
            .does_not_start => "The Git on this computer does not start, so nothing can be taken back and there is no history.",
        };
    }
};

/// What a person does next.
pub const Step = union(enum) {
    /// Nothing: this one works.
    use: api.Provider,
    /// The one that was chosen is not on this computer any more; `provider` works.
    instead: struct { gone: api.Provider, provider: api.Provider },
    /// Sign in to this one.
    sign_in: api.Provider,
    /// This one is here and cannot be used: why, and it can be put right.
    repair: struct { provider: api.Provider, trouble: setup_trouble.Trouble },
    /// There is none: which account does the person have?
    choose,
};

/// **What a look found.** Owns its strings.
pub const Computer = struct {
    allocator: Allocator,
    agents: [provider_count]Agent,
    git: Git,
    /// The proxy the system's settings name, for `program_path.learn`.
    proxy: ?program_path.Proxy = null,
    /// They leave it to a script, which zigame does not read.
    proxy_by_script: bool = false,

    pub fn deinit(self: *Computer) void {
        for (&self.agents) |*agent| freeAgent(self.allocator, agent);
        if (self.proxy) |proxy| system_proxy.release(self.allocator, proxy);
        self.proxy = null;
    }

    /// A computer as an agent session knows it, before anybody has looked: whatever is
    /// there counts as ready.
    pub fn ofDiscoveries(allocator: Allocator, discoveries: []const api.Discovery) Allocator.Error!Computer {
        var agents: [provider_count]Agent = undefined;
        var filled: usize = 0;
        errdefer for (agents[0..filled]) |*agent| freeAgent(allocator, agent);
        for (discoveries, &agents) |found, *agent| {
            agent.* = .{ .found = try discover.cloneDiscovery(allocator, found), .condition = if (found.executable != null) .ready else switch (found.unusable) {
                .no => .missing,
                .does_not_start => .does_not_start,
                .no_answer => .no_answer,
                .too_old => .too_old,
            } };
            filled += 1;
        }
        return .{ .allocator = allocator, .agents = agents, .git = .here };
    }

    pub fn freeAgent(allocator: Allocator, agent: *Agent) void {
        discover.deinitDiscovery(allocator, &agent.found);
        if (agent.command) |command| allocator.free(command);
        agent.command = null;
    }

    pub fn of(self: *const Computer, provider: api.Provider) *const Agent {
        return &self.agents[@backingInt(provider)];
    }

    /// The agents' discoveries for `AgentSession`, whose they are from here on.
    pub fn discoveriesFor(self: *const Computer, allocator: Allocator) Allocator.Error![provider_count]api.Discovery {
        var out: [provider_count]api.Discovery = undefined;
        var filled: usize = 0;
        errdefer for (out[0..filled]) |*discovery| discover.deinitDiscovery(allocator, discovery);
        for (&self.agents, &out) |*agent, *discovery| {
            discovery.* = try discover.cloneDiscovery(allocator, agent.found);
            filled += 1;
        }
        return out;
    }

    /// Whose program `provider`'s is and how it stands, for `setup_trouble.sentence`.
    pub fn about(self: *const Computer, provider: api.Provider) setup_trouble.About {
        const agent = self.of(provider);
        var out = aboutOffer(provider);
        out.version = agent.found.version orelse "";
        out.least_version = discover.leastVersion(provider) orelse "";
        out.by = agent.by;
        out.command = agent.command orelse "";
        out.proxy_by_script = self.proxy_by_script;
        return out;
    }

    /// `provider`'s program, for an install that updates it or puts it right. Another
    /// program that only has its name is none of its business.
    pub fn there(self: *const Computer, provider: api.Provider) ?maker_install.There {
        const agent = self.of(provider);
        if (agent.condition == .missing) return null;
        const path = agent.found.executable orelse agent.found.other_program orelse return null;
        return .{ .path = path, .starts = agent.condition != .does_not_start };
    }

    /// Whether `provider` is a package manager's to update, not its maker's installer's: a
    /// second copy beside that one would leave two.
    pub fn isManaged(self: *const Computer, provider: api.Provider) bool {
        const agent = self.of(provider);
        return agent.condition != .missing and agent.by != .maker;
    }

    /// The agent to begin with: `chosen` when it works, else of those that work the one
    /// used last (in the card's order where nobody knows). Null when none works.
    pub fn best(self: *const Computer, chosen: ?api.Provider) ?api.Provider {
        if (chosen) |wanted| if (api.isOffered(wanted) and self.of(wanted).condition == .ready) return wanted;
        if (self.lastUsed(.ready)) |provider| return provider;
        // One that cannot say whether it knows an account stands behind one that only has
        // to be signed in to: its maker closed it to personal accounts, and many are left over.
        if (self.lastUsed(.signed_out) != null) return null;
        for (api.offered_providers) |provider| if (self.of(provider).condition == .ready) return provider;
        return null;
    }

    fn lastUsed(self: *const Computer, condition: Condition) ?api.Provider {
        var picked: ?api.Provider = null;
        for (api.offered_providers) |provider| {
            const agent = self.of(provider);
            if (agent.condition != condition or (condition == .ready and !tellsItsSignIn(provider))) continue;
            if (picked == null or agent.used_s > self.of(picked.?).used_s) picked = provider;
        }
        return picked;
    }

    /// How many agents work here.
    pub fn working(self: *const Computer) usize {
        var count: usize = 0;
        for (api.offered_providers) |provider| count += @intFromBool(self.of(provider).condition == .ready);
        return count;
    }

    /// **What comes next.** `chosen` is the agent the person picked (in the card, or for
    /// the project). An agent that is here comes before one that is not: signing in is
    /// less than installing.
    pub fn step(self: *const Computer, chosen: ?api.Provider) Step {
        if (self.best(chosen)) |provider| {
            // The person's own pick is not passed over for another that happens to work.
            if (chosen == null or chosen.? == provider) return .{ .use = provider };
        }
        if (chosen) |wanted| switch (self.of(wanted).condition) {
            .ready => return .{ .use = wanted },
            .signed_out => return .{ .sign_in = wanted },
            .too_old => return .{ .repair = .{ .provider = wanted, .trouble = .too_old } },
            .does_not_start => return .{ .repair = .{ .provider = wanted, .trouble = .does_not_start } },
            .no_answer => return .{ .repair = .{ .provider = wanted, .trouble = .no_answer } },
            .missing => if (self.best(null)) |working_one| return .{ .instead = .{ .gone = wanted, .provider = working_one } },
        };
        if (self.lastUsed(.signed_out)) |provider| return .{ .sign_in = provider };
        if (self.lastUsed(.too_old)) |provider| return .{ .repair = .{ .provider = provider, .trouble = .too_old } };
        if (self.lastUsed(.no_answer)) |provider| return .{ .repair = .{ .provider = provider, .trouble = .no_answer } };
        if (self.lastUsed(.does_not_start)) |provider| return .{ .repair = .{ .provider = provider, .trouble = .does_not_start } };
        return .choose;
    }
};

/// Whether `provider` can be asked if it knows an account. Gemini CLI has no such
/// question: its first answer shows it.
pub fn tellsItsSignIn(provider: api.Provider) bool {
    return provider != .gemini;
}

/// "Claude Code is ready.", or what is known of one that cannot be asked.
pub fn readyWords(buffer: []u8, provider: api.Provider) []const u8 {
    const name = setup_offers.of(provider).name;
    if (!tellsItsSignIn(provider)) return std.fmt.bufPrint(buffer, "{s} is here. Its first answer shows whether it is signed in.", .{name}) catch name;
    return std.fmt.bufPrint(buffer, "{s} is ready.", .{name}) catch name;
}

/// `provider`'s maker, its address and how much room it needs, for a sentence.
pub fn aboutOffer(provider: api.Provider) setup_trouble.About {
    const offer = setup_offers.of(provider);
    return .{
        .name = offer.name,
        .maker = offer.maker,
        .host = if (maker_install.recipe(provider)) |one| one.host else "",
        .needs_mb = offer.needs_free_mb.here(),
    };
}

/// What a look needs to know. A test hands in every folder.
pub const Options = struct {
    env: discover.Env,
    homes: maker_install.Homes = .{},
    /// Start what is found (`--version`, sign-in status). Off, whatever is there is `ready`.
    ask: bool = true,
    /// How long one of them may take to say its version.
    answer_limit_ms: i64 = 20_000,
    /// Null looks for Git on `env.path`.
    git: ?Git = null,
    /// The person's own set-ups in use: each agent is looked at as it would be started.
    set_ups: launch.InUse = .{},
    /// A test's: the proxy its computer's settings name.
    proxy: ?program_path.Proxy = null,
};

/// **Look at the computer.** Blocks for as long as the CLIs take: see `Looker`. `io` is
/// the calling thread's own.
pub fn look(allocator: Allocator, io: std.Io, options: Options) Allocator.Error!Computer {
    var agents: [provider_count]Agent = undefined;
    var filled: usize = 0;
    errdefer for (agents[0..filled]) |*agent| Computer.freeAgent(allocator, agent);
    for (std.enums.values(api.Provider), &agents) |provider, *agent| {
        agent.* = try lookAt(allocator, io, options, provider, options.set_ups.of(provider));
        filled += 1;
    }
    const git = options.git orelse try lookForGit(allocator, io, options.env);
    const found: system_proxy.Found = if (options.proxy) |named| .{ .proxy = try system_proxy.copy(allocator, named) } else try system_proxy.find(allocator, io);
    return .{ .allocator = allocator, .agents = agents, .git = git, .proxy = found.proxy, .proxy_by_script = found.by_script };
}

/// **One agent with one set-up** (null: as it is found): the look of `look`, for a list
/// that has several of an agent. The caller's to `freeAgent`.
pub fn lookAt(allocator: Allocator, io: std.Io, options: Options, provider: api.Provider, set_up: ?*const launch.SetUp) Allocator.Error!Agent {
    const found = try discover.discoverWith(allocator, .{ .io = io, .env = options.env, .run_version = options.ask, .set_up = set_up, .answer_limit_ms = options.answer_limit_ms }, provider);
    var agent: Agent = .{ .found = found, .condition = conditionOf(allocator, io, found, options.ask, set_up), .used_s = lastUse(allocator, io, provider, options.homes, set_up) };
    errdefer Computer.freeAgent(allocator, &agent);
    try whoBrought(allocator, io, &agent);
    return agent;
}

/// Fills in who brought `agent`'s program, from where its links lead.
fn whoBrought(allocator: Allocator, io: std.Io, agent: *Agent) Allocator.Error!void {
    const path = agent.found.executable orelse agent.found.other_program orelse return;
    var real_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = if (std.Io.Dir.cwd().realPathFile(io, path, &real_buffer)) |len| real_buffer[0..len] else |_| path;
    agent.by = installed_by.of(agent.found.provider, real);
    // Windows: a package manager's folder holds a small starter, no link.
    const told_by = if (agent.by == .other) path else real;
    if (agent.by == .other) agent.by = installed_by.of(agent.found.provider, path);
    var buffer: [256]u8 = undefined;
    if (installed_by.updateCommand(&buffer, agent.found.provider, told_by)) |command| agent.command = try allocator.dupe(u8, command);
}

/// `look` at this very computer, for a command: the process's own folders, with the
/// `PATH` a new terminal would have.
pub fn lookHere(allocator: Allocator, io: std.Io, set_ups: launch.InUse) !Computer {
    program_path.adoptTerminalPath(allocator, io);
    var environ = try program_path.readEnviron(allocator);
    defer environ.deinit();
    var options = optionsOf(&environ);
    options.set_ups = set_ups;
    const computer = try look(allocator, io, options);
    try program_path.learnProxy(computer.proxy);
    return computer;
}

/// **What a command learns of this computer before a program of its own goes online**, where
/// it does not look at the agents (`lookHere`): the `PATH` a new terminal would have, and the
/// proxy the system's settings name (`named` is a test's). Answers whether the settings leave
/// the proxy to a script.
pub fn learnHere(allocator: Allocator, io: std.Io, named: ?program_path.Proxy) Allocator.Error!bool {
    program_path.adoptTerminalPath(allocator, io);
    if (named) |proxy| {
        try program_path.learnProxy(proxy);
        return false;
    }
    const found = try system_proxy.find(allocator, io);
    defer if (found.proxy) |proxy| system_proxy.release(allocator, proxy);
    try program_path.learnProxy(found.proxy);
    return found.by_script;
}

/// What `environ` says of where to look.
pub fn optionsOf(environ: *const std.process.Environ.Map) Options {
    return .{
        .env = .{
            .path = environ.get("PATH"),
            .home = environ.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME"),
            .local_app_data = environ.get("LOCALAPPDATA"),
            .app_data = environ.get("APPDATA"),
            .program_files = environ.get("ProgramFiles"),
        },
        .homes = .of(environ),
    };
}

fn lookForGit(allocator: Allocator, io: std.Io, env: discover.Env) Allocator.Error!Git {
    const where: git_process.Where = .{ .path = env.path orelse "", .program_files = env.program_files, .local_app_data = env.local_app_data };
    // An old one does most of what is asked of it, and is blamed where it does not.
    if (setup_git.ask(allocator, io, where)) |git| return if (git.fault != null and git.fault.? == .does_not_start) .does_not_start else .here;
    return if (builtin.os.tag == .macos) .apple_offers else .missing;
}

fn conditionOf(allocator: Allocator, io: std.Io, found: api.Discovery, ask: bool, set_up: ?*const launch.SetUp) Condition {
    const executable = found.executable orelse return switch (found.unusable) {
        .no => .missing,
        .does_not_start => .does_not_start,
        .no_answer => .no_answer,
        .too_old => .too_old,
    };
    if (!ask) return .ready;
    return switch (discover.checkSignedIn(allocator, io, executable, found.provider, set_up)) {
        .signed_out => .signed_out,
        .signed_in, .unknown => .ready,
    };
}

/// When `provider`'s own files were last written, from the folders it keeps its
/// conversations in; 0 where there are none. Only their dates are read.
fn lastUse(allocator: Allocator, io: std.Io, provider: api.Provider, homes: maker_install.Homes, set_up: ?*const launch.SetUp) i64 {
    const home = homes.home orelse return 0;
    const own: ?[]const u8 = if (set_up) |one| if (one.account.folder.len > 0) one.account.folder else null else null;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root: []const u8 = switch (provider) {
        .claude => own orelse homes.claude_config orelse std.fs.path.join(arena, &.{ home, ".claude" }) catch return 0,
        .codex => own orelse homes.codex_home orelse std.fs.path.join(arena, &.{ home, ".codex" }) catch return 0,
        .gemini => std.fs.path.join(arena, &.{ home, ".gemini", "tmp" }) catch return 0,
        .antigravity => std.fs.path.join(arena, &.{ home, ".gemini", "antigravity-cli" }) catch return 0,
    };
    const names: []const []const u8 = switch (provider) {
        .claude => &.{ "history.jsonl", "projects" },
        .codex => &.{ "history.jsonl", "sessions" },
        .gemini => &.{"."},
        .antigravity => &.{ "brain", "conversations" },
    };
    var newest: i64 = 0;
    for (names) |name| {
        const path = std.fs.path.join(arena, &.{ root, name }) catch return newest;
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        newest = @max(newest, stat.mtime.toSeconds());
    }
    return newest;
}

// ─── Off the frame ───────────────────────────────────────────────────────────

/// **A look on a thread of its own.** `start` it, `poll` it every frame, `destroy` it.
pub const Looker = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    environ: std.process.Environ.Map,
    mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    options: ?Options,
    /// Held while it looks.
    set_ups: launch.InUse,
    answer: ?Computer = null,
    failed: bool = false,

    /// Look at this computer with the set-ups in use, or at what a test's `options` say
    /// (its strings outlive the look).
    pub fn start(allocator: Allocator, options: ?Options, set_ups: launch.InUse) error{ OutOfMemory, NoThread }!*Looker {
        if (options == null) program_path.adoptTerminalPath(allocator, blocking_io.io());
        const self = try allocator.create(Looker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init(std.heap.page_allocator, .{}),
            .environ = program_path.readEnviron(allocator) catch return error.OutOfMemory,
            .options = options,
            .set_ups = set_ups.retain(),
        };
        errdefer self.set_ups.release();
        errdefer self.environ.deinit();
        errdefer self.threaded.deinit();
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return error.NoThread;
        return self;
    }

    fn run(self: *Looker) void {
        const io = self.threaded.io();
        // The page allocator: this thread shares no allocator with the frame.
        var options = self.options orelse optionsOf(&self.environ);
        options.set_ups = self.set_ups;
        const found = look(std.heap.page_allocator, io, options);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (found) |computer| self.answer = computer else |_| self.failed = true;
    }

    /// What it found, once, the caller's to `deinit`; null while it looks. A look that ran
    /// out of memory is an empty computer's.
    pub fn poll(self: *Looker) ?Computer {
        const io = self.threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const found = self.answer orelse return null;
        self.answer = null;
        program_path.learnProxy(found.proxy) catch {}; // no memory: as before
        return found;
    }

    /// Whether it gave up (no memory).
    pub fn gaveUp(self: *Looker) bool {
        const io = self.threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.failed;
    }

    /// Waits for the thread: a look is a few short commands with a time limit each.
    pub fn destroy(self: *Looker) void {
        if (self.thread) |thread| thread.join();
        if (self.answer) |*computer| computer.deinit();
        self.set_ups.release();
        self.environ.deinit();
        self.threaded.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

test {
    _ = @import("setup_tests.zig");
}
