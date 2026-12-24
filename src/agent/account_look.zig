//! **How every account of every agent stands on this computer**: ready, not signed in, not
//! installed, too old, or what is wrong with it. One look, for Settings and for
//! `zigame agent-setup accounts`. It starts each program, once an account: never on a frame
//! (`Asked` is the thread beside the window).
const std = @import("std");
const account_mod = @import("account.zig");
const accounts = @import("accounts.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const setup = @import("setup.zig");
const setup_offers = @import("setup_offers.zig");
const program_path = @import("../util/program_path.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Provider = api.Provider;

/// One account. Its strings are the `Standings`'.
pub const Standing = struct {
    provider: Provider,
    /// `accounts.Entry`'s; the agent's bare name is the usual one.
    id: []const u8,
    /// Never "".
    name: []const u8,
    /// What the person set, without any secret; null for an agent as it is found.
    account: ?account_mod.Account,
    /// Null: it can't be started, and `problem` says why.
    condition: ?setup.Condition,
    problem: []const u8 = "",
    path: ?[]const u8 = null,
    version: ?[]const u8 = null,
    /// What it is started with brings its sign-in: the program has none of its own to offer.
    brings_sign_in: bool = false,
    /// The name of the account before it that keeps its things in the same folder, so that
    /// one sign-in is both's; "" for a folder of its own.
    shares_with: []const u8 = "",

    pub fn isUsual(self: Standing) bool {
        return account_mod.isUsualId(self.provider, self.id);
    }

    /// In a few words, or the sentence of what is wrong.
    pub fn words(self: Standing) []const u8 {
        return if (self.condition) |condition| condition.words() else self.problem;
    }
};

/// Every account, each agent's together and its usual one first.
pub const Standings = struct {
    arena: std.heap.ArenaAllocator,
    condition: accounts.Condition = .fine,
    all: []const Standing = &.{},

    pub fn deinit(self: *Standings) void {
        self.arena.deinit();
    }
};

/// **Look at them all.** `options` says where programs are looked for. The caller's to
/// `deinit`.
pub fn look(allocator: Allocator, io: std.Io, options: setup.Options, place: accounts.Place) Allocator.Error!Standings {
    var out: Standings = .{ .arena = .init(allocator) };
    errdefer out.deinit();
    var book = try accounts.read(allocator, io, place);
    defer book.deinit();
    out.condition = book.condition;
    const arena = out.arena.allocator();
    var all: std.ArrayList(Standing) = .empty;
    for (api.offered_providers) |provider| {
        try all.append(arena, try one(allocator, arena, io, options, place, provider, book.usual(provider)));
        for (book.entries) |entry| {
            if (entry.account.agent != provider or entry.account.isUsual()) continue;
            try all.append(arena, try one(allocator, arena, io, options, place, provider, entry));
            const other = try book.sharesWith(arena, provider, entry.account.id, place.home, movedFolder(options, provider)) orelse continue;
            for (all.items) |before| if (before.provider == provider and std.mem.eql(u8, before.id, other)) {
                all.items[all.items.len - 1].shares_with = before.name;
            };
        }
    }
    out.all = all.items;
    return out;
}

/// The folder this computer's own variable names for `provider`, for `Book.sharesWith`.
pub fn movedFolder(options: setup.Options, provider: Provider) ?[]const u8 {
    return switch (provider) {
        .claude => options.homes.claude_config,
        .codex => options.homes.codex_home,
        .gemini, .antigravity => null,
    };
}

fn one(allocator: Allocator, arena: Allocator, io: std.Io, options: setup.Options, place: accounts.Place, provider: Provider, entry: ?accounts.Entry) Allocator.Error!Standing {
    var out: Standing = .{ .provider = provider, .id = @tagName(provider), .name = setup_offers.of(provider).name, .account = null, .condition = null };
    var set_up: ?*launch.SetUp = null;
    defer if (set_up) |held| held.release();
    if (entry) |there| {
        out.id = try arena.dupe(u8, there.account.id);
        if (there.account.name.len > 0) out.name = try arena.dupe(u8, there.account.name);
        out.account = try copyOf(arena, there.account);
        switch (try accounts.ready(allocator, io, place, there)) {
            .set_up => |made| set_up = made,
            .problem => |problem| {
                var buffer: [account_mod.max_sentence]u8 = undefined;
                out.problem = try arena.dupe(u8, problem.sentence(&buffer));
                return out;
            },
        }
        out.brings_sign_in = account_mod.bringsSignIn(there.account);
    }
    var agent = try setup.lookAt(allocator, io, options, provider, set_up);
    defer setup.Computer.freeAgent(allocator, &agent);
    out.condition = agent.condition;
    if (agent.found.executable) |path| out.path = try arena.dupe(u8, path);
    if (agent.found.version) |version| out.version = try arena.dupe(u8, version);
    return out;
}

/// `account` in `arena`. A secret has no value in the book, and none here.
fn copyOf(arena: Allocator, account: account_mod.Account) Allocator.Error!account_mod.Account {
    var out = account;
    inline for (.{ "id", "name", "program", "folder" }) |field| @field(out, field) = try arena.dupe(u8, @field(account, field));
    const variables = try arena.dupe(account_mod.Variable, account.variables);
    for (variables) |*variable| variable.* = .{ .name = try arena.dupe(u8, variable.name), .value = if (variable.secret) "" else try arena.dupe(u8, variable.value), .secret = variable.secret };
    out.variables = variables;
    inline for (.{ "arguments", "models" }) |field| {
        const texts = try arena.dupe([]const u8, @field(account, field));
        for (texts) |*text| text.* = try arena.dupe(u8, text.*);
        @field(out, field) = texts;
    }
    return out;
}

// ─── Off the frame ───────────────────────────────────────────────────────────

/// **A look on a thread of its own.** Start it, ask `poll` once a frame, `destroy` it.
pub const Asked = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    environ: std.process.Environ.Map,
    options: ?setup.Options,
    place: accounts.Place,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    answer: ?Standings = null,

    /// `options` and `place` are a test's, and outlive the look; null is this computer.
    pub fn start(allocator: Allocator, options: ?setup.Options, place: accounts.Place) error{ OutOfMemory, NoThread }!*Asked {
        if (options == null) program_path.adoptTerminalPath(allocator, blocking_io.io());
        const self = try allocator.create(Asked);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init(std.heap.page_allocator, .{}),
            .environ = program_path.readEnviron(allocator) catch return error.OutOfMemory,
            .options = options,
            .place = place,
        };
        errdefer self.environ.deinit();
        errdefer self.threaded.deinit();
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return error.NoThread;
        return self;
    }

    fn run(self: *Asked) void {
        // The page allocator: this thread shares no allocator with the frame.
        self.answer = look(std.heap.page_allocator, self.threaded.io(), self.options orelse setup.optionsOf(&self.environ), self.place) catch null;
        self.done.store(true, .release);
    }

    /// Whether it is over.
    pub fn isDone(self: *const Asked) bool {
        return self.done.load(.acquire);
    }

    /// What it found, once, the caller's to `deinit`; null while it looks, and when there
    /// was no memory for it.
    pub fn take(self: *Asked) ?Standings {
        if (!self.isDone()) return null;
        const found = self.answer;
        self.answer = null;
        return found;
    }

    /// Waits for a look that is still under way.
    pub fn destroy(self: *Asked) void {
        if (self.thread) |thread| thread.join();
        if (self.answer) |*unread| unread.deinit();
        self.threaded.deinit();
        self.environ.deinit();
        self.allocator.destroy(self);
    }
};

test {
    _ = @import("account_look_tests.zig");
}
