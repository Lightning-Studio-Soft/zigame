//! **Which of the person's accounts the agents of one project run with**
//! (`agent/accounts.zig`): read as the project opens, as an account changes and as the
//! person picks another, so a turn, the question whether it is signed in and the list of its
//! models are all one account's.
//!
//! Where a choice can't be kept to (the account is gone, something in it is wrong, the
//! project's files name one the person never chose here) nothing is started, and `stopped`
//! says why: another account in its place would spend somebody else's money.
const std = @import("std");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const api = @import("../agent/api.zig");
const launch = @import("../agent/launch.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const state_file = @import("../agent/state_file.zig");
const blocking_io = @import("../util/blocking_io.zig");
const permissions = @import("../project/permissions.zig");
const program_path = @import("../util/program_path.zig");
const Project = @import("../project/project.zig").Project;

const Allocator = std.mem.Allocator;
const Provider = api.Provider;
const log = @import("../util/log.zig").scoped(.agent);

/// The agents something changed for.
pub const Changed = std.EnumSet(Provider);

/// One account as it is chosen from.
pub const Offer = struct {
    /// `accounts.Entry`'s; the agent's bare name is the usual one.
    id: []const u8,
    /// Never "": the usual one has the agent's name until the person gives it another.
    name: []const u8,
};

pub const SessionAccounts = struct {
    allocator: Allocator,
    place: accounts.Place,
    /// What the file said when it was last read.
    book: ?accounts.Book = null,
    in_use: launch.InUse = .{},
    each: [std.enums.values(Provider).len]One = @splat(.{}),
    /// `accounts.generation()` when the file was read.
    generation: u32 = 0,
    /// Which files those were.
    stamp: accounts.Stamp = .{},
    /// When they were last looked at (`isBehind`), and how often they are.
    looked_ms: i64 = 0,
    look_every_ms: i64 = 1000,

    const One = struct {
        /// The account's id; null is the usual one.
        id: ?[]u8 = null,
        /// Why nothing is started.
        stopped: ?[]u8 = null,
        /// It is not in the person's file (any more), or that file can't be read.
        gone: bool = false,
        /// It is there, and only this project's own files name it: the person may say yes.
        unsure: bool = false,
        /// The person wants the agent as it is found though their file can't be read: for
        /// as long as this project is open.
        as_found: bool = false,
        /// The project has been open with it: no choice for another project counts here.
        open: bool = false,
        /// Their file says whose conversation this project has (`noteConversation`).
        noted: bool = false,
    };

    /// `place` is copied; null is this computer's (`accounts.Place.ofThisComputer`).
    pub fn init(allocator: Allocator, place: ?accounts.Place) SessionAccounts {
        const own: accounts.Place = if (place) |given| .{
            .folder = if (given.folder) |folder| allocator.dupe(u8, folder) catch null else null,
            .home = if (given.home) |home| allocator.dupe(u8, home) catch null else null,
        } else .ofThisComputer(allocator);
        return .{ .allocator = allocator, .place = own };
    }

    pub fn deinit(self: *SessionAccounts) void {
        self.in_use.release();
        for (&self.each) |*one| {
            if (one.id) |id| self.allocator.free(id);
            if (one.stopped) |line| self.allocator.free(line);
        }
        if (self.book) |*book| book.deinit();
        self.place.deinit(self.allocator);
    }

    /// The account `provider` runs with, by id; null is the usual one.
    pub fn idOf(self: *const SessionAccounts, provider: Provider) ?[]const u8 {
        return self.each[@backingInt(provider)].id;
    }

    /// Its set-up; null is the agent as it is found.
    pub fn of(self: *const SessionAccounts, provider: Provider) ?*launch.SetUp {
        return self.in_use.of(provider);
    }

    /// **Why `provider` is not started**, a sentence for the person; null when it can be.
    pub fn stopped(self: *const SessionAccounts, provider: Provider) ?[]const u8 {
        return self.each[@backingInt(provider)].stopped;
    }

    /// Whether the account that was asked for can be chosen all the same: nothing is wrong
    /// with it, the person has only not said so for this project. So can the agent as it is
    /// found, where the file with the accounts can't be read.
    pub fn canStillBeChosen(self: *const SessionAccounts, provider: Provider) bool {
        const one = &self.each[@backingInt(provider)];
        return one.unsure or (one.gone and one.id == null);
    }

    /// The program the account names; "" is the one that is found.
    pub fn programOf(self: *const SessionAccounts, provider: Provider) []const u8 {
        return if (self.of(provider)) |set_up| set_up.account.program else "";
    }

    /// `provider`'s accounts one after the other, the usual one first; null after the last.
    /// The strings live until the file is read again.
    pub fn offerAt(self: *const SessionAccounts, provider: Provider, index: usize) ?Offer {
        const usual_name = setup_offers.of(provider).name;
        const book = if (self.book) |*read_one| read_one else return if (index == 0) .{ .id = @tagName(provider), .name = usual_name } else null;
        if (index == 0) {
            const entry = book.usual(provider) orelse return .{ .id = @tagName(provider), .name = usual_name };
            return .{ .id = @tagName(provider), .name = if (entry.account.name.len > 0) entry.account.name else usual_name };
        }
        var left = index;
        for (book.entries) |entry| {
            if (entry.account.agent != provider or entry.account.isUsual()) continue;
            left -= 1;
            if (left == 0) return .{ .id = entry.account.id, .name = entry.account.name };
        }
        return null;
    }

    /// Whether the account `provider` had here can't be used any more: it was removed, or
    /// the file it is in can't be read.
    pub fn isLost(self: *const SessionAccounts, provider: Provider) bool {
        const one = &self.each[@backingInt(provider)];
        return one.gone and one.id != null;
    }

    /// The name of the account `provider` runs with, where it has more than one; "" where
    /// there is nothing to tell apart.
    pub fn nameOf(self: *const SessionAccounts, provider: Provider) []const u8 {
        const id = self.idOf(provider) orelse @tagName(provider);
        if (self.offerAt(provider, 1) == null) return "";
        var index: usize = 0;
        while (self.offerAt(provider, index)) |offer| : (index += 1) if (std.mem.eql(u8, offer.id, id)) return offer.name;
        return "";
    }

    /// What the agent is called where its accounts have to be told apart: "Claude Code: Work".
    pub fn titleOf(self: *const SessionAccounts, provider: Provider, agent_name: []const u8, buffer: []u8) []const u8 {
        const name = self.nameOf(provider);
        if (name.len == 0 or std.mem.eql(u8, name, agent_name)) return agent_name;
        return std.fmt.bufPrint(buffer, "{s}: {s}", .{ agent_name, name }) catch agent_name;
    }

    /// The models the person named for `provider`'s account, beside the agent's own.
    pub fn modelsOf(self: *const SessionAccounts, provider: Provider) []const []const u8 {
        return if (self.of(provider)) |set_up| set_up.account.models else &.{};
    }

    /// **Whether the person's file is another than the one that was read.** What this
    /// window changed is known at once; another window's change, or a terminal's, is seen
    /// at the next look.
    pub fn isBehind(self: *SessionAccounts) bool {
        if (accounts.generation() != self.generation) return true;
        const now = std.Io.Timestamp.now(blocking_io.io(), .awake).toMilliseconds();
        if (now - self.looked_ms < self.look_every_ms) return false;
        self.looked_ms = now;
        return !std.meta.eql(accounts.stampOf(blocking_io.io(), self.place), self.stamp);
    }

    /// **Read the file again**, for every agent in `project`. Answers for which of them a
    /// program would be started otherwise than before.
    pub fn read(self: *SessionAccounts, project: *const Project) Allocator.Error!Changed {
        const now = accounts.generation();
        // Before the file: a change that comes in between is seen at the next look.
        const stamp = accounts.stampOf(blocking_io.io(), self.place);
        const book = try accounts.read(self.allocator, blocking_io.io(), self.place);
        if (self.book) |*old| old.deinit();
        self.book = book;
        self.generation = now;
        self.stamp = stamp;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        var changed: Changed = .empty;
        for (std.enums.values(Provider)) |provider| {
            if (try self.take(arena_state.allocator(), project, provider)) changed.insert(provider);
        }
        return changed;
    }

    /// What the book says about `provider` in `project` counts from here on.
    fn take(self: *SessionAccounts, arena: Allocator, project: *const Project, provider: Provider) Allocator.Error!bool {
        const one = &self.each[@backingInt(provider)];
        const book = &self.book.?;
        const agent_name = setup_offers.of(provider).name;
        var id: ?[]const u8 = null;
        var why: ?[]const u8 = null;
        var entry: ?accounts.Entry = null;
        var unsure = false;
        var conversation = state_file.conversationIn(arena, project, provider);
        if (one.open and conversation == .none) conversation = .{ .open_with = one.id };
        if (!one.as_found) switch (book.choiceFor(project.root, provider, conversation)) {
            .usual => entry = book.usual(provider),
            .account => |chosen| {
                id = chosen.account.id;
                entry = chosen;
            },
            .gone => |gone| {
                // A file that can't be read says nothing about whose conversation this is.
                if (gone.why != .removed) id = one.id else if (account_mod.isIdSafe(gone.id)) id = gone.id;
                why = switch (gone.why) {
                    .unreadable, .newer => book.condition.sentence(),
                    .removed => if (gone.name.len > 0)
                        try std.fmt.allocPrint(arena, "{s} is no longer set up. Choose which account {s} uses here.", .{ gone.name, agent_name })
                    else
                        try std.fmt.allocPrint(arena, "The account this project used is no longer set up. Choose which account {s} uses here.", .{agent_name}),
                };
            },
            .unsure => |named| {
                unsure = true;
                id = named.account.id;
                why = try std.fmt.allocPrint(arena, "This project's files name your account {s}, which you have not chosen here. Choose which account {s} uses here.", .{ named.account.name, agent_name });
            },
        };
        var set_up: ?*launch.SetUp = null;
        errdefer if (set_up) |made| made.release();
        if (entry) |chosen| switch (try accounts.ready(self.allocator, blocking_io.io(), self.place, chosen)) {
            .set_up => |made| set_up = made,
            .problem => |problem| {
                var buffer: [account_mod.max_sentence]u8 = undefined;
                const name = if (chosen.account.name.len > 0) chosen.account.name else agent_name;
                why = try std.fmt.allocPrint(arena, "{s} can't start. {s}", .{ name, problem.sentence(&buffer) });
            },
        };
        const same_id = sameOptional(one.id, id);
        const changed = !same_id or !sameOptional(one.stopped, why) or !launch.startsTheSame(self.in_use.of(provider), set_up);
        const kept_id: ?[]u8 = if (id) |text| try self.allocator.dupe(u8, text) else null;
        errdefer if (kept_id) |text| self.allocator.free(text);
        const kept_why: ?[]u8 = if (why) |text| try self.allocator.dupe(u8, text) else null;
        if (one.id) |old| self.allocator.free(old);
        if (one.stopped) |old| self.allocator.free(old);
        one.id = kept_id;
        one.stopped = kept_why;
        one.gone = why != null and entry == null and !unsure;
        one.unsure = unsure;
        if (why == null) one.open = true;
        if (!same_id) one.noted = false;
        self.in_use.put(provider, set_up);
        return changed;
    }

    /// **The person chose `id` for `provider` in `project`** (the agent's bare name: the
    /// usual one).
    pub fn choose(self: *SessionAccounts, project: *const Project, provider: Provider, id: []const u8) accounts.WriteError!void {
        const one = &self.each[@backingInt(provider)];
        if (accounts.choose(self.allocator, blocking_io.io(), self.place, project.root, provider, id)) {
            one.as_found = false;
        } else |err| switch (err) {
            // Nothing can keep it, and the agent as it is found needs nothing kept.
            error.NoPlace, error.FileNotOurs => {
                if (!account_mod.isUsualId(provider, id)) return err;
                one.as_found = true;
            },
            else => return err,
        }
        _ = try self.read(project);
    }

    /// **`project` has a conversation of `provider`'s account from here on**: the person's
    /// own file says so, for a file of the project's can't be believed.
    pub fn noteConversation(self: *SessionAccounts, project: *const Project, provider: Provider) void {
        const one = &self.each[@backingInt(provider)];
        const id = one.id orelse return;
        if (one.noted or one.stopped != null) return;
        accounts.remember(self.allocator, blocking_io.io(), self.place, project.root, provider, id) catch |err| {
            log.warn("whose conversation this project has was not written down: {s}", .{@errorName(err)});
            return;
        };
        one.noted = true;
    }

    /// The folder `provider`'s account works in, in `arena`; null when nobody can say, as of
    /// one that was removed: its conversation is no other account's.
    pub fn folderOf(self: *const SessionAccounts, arena: Allocator, provider: Provider) Allocator.Error!?[]const u8 {
        const one = &self.each[@backingInt(provider)];
        // One that only can't start has its folder all the same.
        if (one.stopped != null and self.book != null) return self.folderOfId(arena, provider, one.id orelse @tagName(provider));
        const computer = program_path.readEnviron(arena) catch return null;
        return launch.folderOf(arena, provider, self.of(provider), &computer);
    }

    /// The same for the account `id`, in use or not.
    pub fn folderOfId(self: *const SessionAccounts, arena: Allocator, provider: Provider, id: []const u8) Allocator.Error!?[]const u8 {
        const book = if (self.book) |*read_one| read_one else return self.folderOf(arena, provider);
        const entry = book.find(id);
        if (entry == null and !account_mod.isUsualId(provider, id)) return null;
        if (entry) |there| if (there.account.folder.len > 0) return try account_mod.expand(arena, there.account.folder, self.place.home);
        const computer = program_path.readEnviron(arena) catch return null;
        return launch.folderOf(arena, provider, null, &computer);
    }
};

/// Whether two folders are one, and so are the conversations in them.
pub fn sameFolder(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return false;
    return permissions.samePath(left.?, right.?);
}

fn sameOptional(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

test {
    _ = @import("session_accounts_tests.zig");
}
