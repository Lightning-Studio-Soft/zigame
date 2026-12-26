//! **The person's accounts on disk**, and which one a project uses. Two files in their own
//! folder, beside `signing.json`, never in a project:
//!
//! ```json
//! { "zigame_agents": 1, "next": { "claude": 3 },
//!   "accounts": [ { "id": "claude-2", "agent": "claude", "name": "Work", "program": "",
//!     "folder": "~/.claude-work", "arguments": [], "models": [],
//!     "variables": [ { "name": "ANTHROPIC_AUTH_TOKEN", "secret": true } ] } ],
//!   "last": { "claude": "claude-2" },
//!   "projects": { "/path/to/project": { "claude": "claude-2" } },
//!   "removed": [ { "id": "claude-1", "name": "Old" } ] }
//! ```
//!
//! `agents.json` holds no secret: a variable that is one has no value there. The values are in
//! `agent-secrets.json`, the person's alone from its first byte (0600):
//!
//! ```json
//! { "zigame_agent_secrets": 1, "values": { "claude-2": { "ANTHROPIC_AUTH_TOKEN": "…" } } }
//! ```
//!
//! - An id is used once, ever: another account would take over the conversations and the
//!   secrets of the one that had it.
//! - What this zigame does not know (a key, an agent of a later one) is kept as it is.
//! - A file of a later format is read by nobody here, and never written over.
//! - Every change reads the files again under a lock: two windows lose nothing of each other.
//!
//! A test names a folder of its own (`Place`); a test build finds none by itself.
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const held_file = @import("../util/held_file.zig");
const permissions = @import("../project/permissions.zig");
const program_path = @import("../util/program_path.zig");
const shared_file = @import("../util/shared_file.zig");
const signing = @import("../package/signing.zig");

const Account = account_mod.Account;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const ObjectMap = std.json.ObjectMap;
const Problem = account_mod.Problem;
const Provider = api.Provider;
const Value = std.json.Value;
const Variable = account_mod.Variable;
const log = @import("../util/log.zig").scoped(.agent);

pub const file_name = "agents.json";
pub const secrets_name = "agent-secrets.json";
/// Beside either of them while it is written.
pub const staged_suffix = ".new";
const lock_name = "agents.lock";

const version_key = "zigame_agents";
const secrets_version_key = "zigame_agent_secrets";
const format_version = 1;

/// Larger than either file gets, by far.
const max_file_bytes = 512 * 1024;

/// Names another folder for the two files (a trial of zigame that leaves the person's alone).
pub const override_variable = "ZIGAME_AGENT_ACCOUNTS";

const private_file: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

// ─── Where ───────────────────────────────────────────────────────────────────

/// Where the files are, and the home folder a `~` stands for.
pub const Place = struct {
    /// Null: no account can be kept, and there is none.
    folder: ?[]const u8 = null,
    home: ?[]const u8 = null,

    pub const none: Place = .{};

    /// The person's own; `none` in a test build without `override_variable`. The caller's
    /// to `deinit`.
    pub fn ofThisComputer(allocator: Allocator) Place {
        var environ = program_path.readEnviron(allocator) catch return .none;
        defer environ.deinit();
        const said = environ.get(launch.home_variable) orelse "";
        const home: ?[]const u8 = if (said.len > 0) allocator.dupe(u8, said) catch null else null;
        if (environ.get(override_variable)) |asked| if (asked.len > 0) return .{ .folder = allocator.dupe(u8, asked) catch null, .home = home };
        if (builtin.is_test) return .{ .home = home };
        const beside = signing.configPathFrom(allocator, &environ) orelse return .{ .home = home };
        defer allocator.free(beside);
        const folder = std.fs.path.dirname(beside) orelse return .{ .home = home };
        return .{ .folder = allocator.dupe(u8, folder) catch null, .home = home };
    }

    pub fn deinit(self: *Place, allocator: Allocator) void {
        if (self.folder) |folder| allocator.free(folder);
        if (self.home) |home| allocator.free(home);
        self.* = .none;
    }
};

// ─── Reading ─────────────────────────────────────────────────────────────────

/// How the file stood when it was read.
pub const Condition = enum {
    /// There is none, or it is read.
    fine,
    /// It is there and is not one of ours, or damaged.
    unreadable,
    /// A later zigame's.
    newer,

    /// Why nothing can be changed, for a person.
    pub fn sentence(self: Condition) []const u8 {
        return switch (self) {
            .fine => "",
            .unreadable => "zigame can't read your accounts: the file agents.json in its settings folder is damaged. Mend it or delete it.",
            .newer => "A newer zigame keeps your accounts on this computer. Update this one to use them.",
        };
    }
};

/// One account in the file.
pub const Entry = struct {
    account: Account,
    /// A field of it is not what it should be: nothing is started with it.
    broken: bool = false,
};

/// Which account a project's agent runs with.
pub const Choice = union(enum) {
    /// The agent as it is found, or the usual account where the person changed it.
    usual,
    account: Entry,
    /// It was chosen and is not there: the person chooses, and nothing is sent before.
    gone: Gone,
    /// A file in the project says its conversation is this account's, and the person never
    /// chose that here: a stranger's project may say so too. The person chooses.
    unsure: Entry,

    pub const Gone = struct {
        /// "" when the file can't say.
        id: []const u8 = "",
        /// "" when nobody knows it any more.
        name: []const u8 = "",
        why: enum { removed, unreadable, newer } = .removed,
    };
};

/// Whose conversation a project has with an agent, from its own files (`state_file.State`).
pub const Conversation = union(enum) {
    /// None yet, and the project is open with this account; null is the usual one.
    open_with: ?[]const u8,
    none,
    /// The usual one's: every conversation from before there were accounts.
    usual,
    of: []const u8,
};

/// **What the file says**, as it was read. Its strings are its own.
pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    condition: Condition = .fine,
    entries: []const Entry = &.{},
    root: ObjectMap = .empty,

    pub fn deinit(self: *Book) void {
        self.arena.deinit();
    }

    pub fn find(self: *const Book, id: []const u8) ?Entry {
        for (self.entries) |entry| if (std.mem.eql(u8, entry.account.id, id)) return entry;
        return null;
    }

    /// The person's changes to `provider` as it is found; null where there are none.
    pub fn usual(self: *const Book, provider: Provider) ?Entry {
        return self.find(@tagName(provider));
    }

    /// How many accounts `provider` has here, the usual one with them.
    pub fn countOf(self: *const Book, provider: Provider) usize {
        var count: usize = 1;
        for (self.entries) |entry| count += @intFromBool(entry.account.agent == provider and !entry.account.isUsual());
        return count;
    }

    /// **Which account `project`'s `provider` runs with.** What the person chose for this
    /// project; else whose conversation it goes on with; else, for a project that has none
    /// yet, what they chose last.
    pub fn choiceFor(self: *const Book, project: []const u8, provider: Provider, conversation: Conversation) Choice {
        switch (self.condition) {
            .fine => {},
            .unreadable => return .{ .gone = .{ .why = .unreadable } },
            .newer => return .{ .gone = .{ .why = .newer } },
        }
        if (self.chosenIn(project, provider)) |id| return self.entryOr(provider, id);
        switch (conversation) {
            .usual => return .usual,
            .of => |id| {
                if (account_mod.isUsualId(provider, id)) return .usual;
                const entry = self.find(id) orelse return .{ .gone = .{ .id = id, .name = self.nameOfRemoved(id) } };
                return if (entry.account.agent == provider) .{ .unsure = entry } else .usual;
            },
            // What is chosen last in another project says nothing of one that is open.
            .open_with => |id| return if (id) |one| self.entryOr(provider, one) else .usual,
            .none => {},
        }
        const last = objectIn(self.root, "last") orelse return .usual;
        const id = textIn(last, @tagName(provider)) orelse return .usual;
        const entry = self.find(id) orelse return .usual;
        return if (entry.account.agent == provider and !entry.account.isUsual()) .{ .account = entry } else .usual;
    }

    /// **Whose folder the account `id` keeps its things in too**, by id: the first in the
    /// list with the same one, so the two have one sign-in. Null for an account that has its
    /// folder to itself, or is that first one. `home` is what a `~` stands for, `moved` the
    /// folder this computer's own variable names (`CLAUDE_CONFIG_DIR`), if it does.
    pub fn sharesWith(self: *const Book, arena: Allocator, provider: Provider, id: []const u8, home: ?[]const u8, moved: ?[]const u8) Allocator.Error!?[]const u8 {
        if (account_mod.isUsualId(provider, id)) return null;
        const own = try folderIn(arena, provider, self.find(id), home, moved);
        if (permissions.samePath(own, try folderIn(arena, provider, self.usual(provider), home, moved))) return @tagName(provider);
        for (self.entries) |entry| {
            if (entry.account.agent != provider or entry.account.isUsual()) continue;
            if (std.mem.eql(u8, entry.account.id, id)) return null;
            if (permissions.samePath(own, try folderIn(arena, provider, entry, home, moved))) return entry.account.id;
        }
        return null;
    }

    fn folderIn(arena: Allocator, provider: Provider, entry: ?Entry, home: ?[]const u8, moved: ?[]const u8) Allocator.Error![]const u8 {
        const own = if (entry) |there| there.account.folder else "";
        if (own.len > 0 and account_mod.folderVariable(provider) != null) return account_mod.expand(arena, own, home);
        if (moved) |folder| if (folder.len > 0) return folder;
        return account_mod.expand(arena, try std.fmt.allocPrint(arena, "~/{s}", .{account_mod.usualFolder(provider)}), home);
    }

    /// What the person chose for `project`, by id.
    pub fn chosenIn(self: *const Book, project: []const u8, provider: Provider) ?[]const u8 {
        const projects = objectIn(self.root, "projects") orelse return null;
        const key = keyOf(projects, project) orelse return null;
        const chosen = projects.get(key).?;
        return if (chosen == .object) textIn(chosen.object, @tagName(provider)) else null;
    }

    fn entryOr(self: *const Book, provider: Provider, id: []const u8) Choice {
        if (account_mod.isUsualId(provider, id)) return .usual;
        const entry = self.find(id) orelse return .{ .gone = .{ .id = id, .name = self.nameOfRemoved(id) } };
        return if (entry.account.agent == provider) .{ .account = entry } else .{ .gone = .{ .id = id } };
    }

    fn nameOfRemoved(self: *const Book, id: []const u8) []const u8 {
        const removed = self.root.get("removed") orelse return "";
        if (removed != .array) return "";
        for (removed.array.items) |one| {
            if (one != .object) continue;
            const its_id = textIn(one.object, "id") orelse continue;
            if (std.mem.eql(u8, its_id, id)) return textIn(one.object, "name") orelse "";
        }
        return "";
    }
};

/// **Read the file.** One that is not there is an empty book. The caller's to `deinit`.
pub fn read(allocator: Allocator, io: std.Io, place: Place) Allocator.Error!Book {
    var book: Book = .{ .arena = .init(allocator) };
    errdefer book.deinit();
    const folder = place.folder orelse return book;
    const arena = book.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ folder, file_name });
    const text = Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return book,
        else => {
            log.warn("{s} is not read: {s}", .{ file_name, @errorName(err) });
            book.condition = .unreadable;
            return book;
        },
    };
    book.root = try parseFile(arena, text, version_key, &book.condition);
    if (book.condition == .fine) book.entries = try entriesOf(arena, book.root);
    return book;
}

/// Which files the two are, so that a change of another zigame's is seen.
pub const Stamp = struct {
    files: [2]File = @splat(.{}),

    const File = struct { inode: std.Io.File.INode = 0, size: u64 = 0, nanos: i96 = 0 };
};

/// The two as they stand on the disk. One that is not there has no size and no time.
pub fn stampOf(io: std.Io, place: Place) Stamp {
    var stamp: Stamp = .{};
    const folder = place.folder orelse return stamp;
    for ([_][]const u8{ file_name, secrets_name }, &stamp.files) |name, *file| {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        var memory: std.heap.FixedBufferAllocator = .init(&buffer);
        const path = std.fs.path.join(memory.allocator(), &.{ folder, name }) catch continue;
        const stat = Dir.cwd().statFile(io, path, .{}) catch continue;
        file.* = .{ .inode = stat.inode, .size = stat.size, .nanos = stat.mtime.nanoseconds };
    }
    return stamp;
}

/// The object in `text`, when it is a file of ours that this zigame can read.
fn parseFile(arena: Allocator, text: []const u8, key: []const u8, condition: *Condition) Allocator.Error!ObjectMap {
    const root = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            condition.* = .unreadable;
            return .empty;
        },
    };
    const version: Value = if (root == .object) root.object.get(key) orelse .null else .null;
    if (version != .integer or version.integer < 1) {
        condition.* = .unreadable;
        return .empty;
    }
    if (version.integer > format_version) {
        condition.* = .newer;
        return .empty;
    }
    return root.object;
}

/// The accounts of agents this zigame knows. Another is left in the file, unseen.
fn entriesOf(arena: Allocator, root: ObjectMap) Allocator.Error![]const Entry {
    const list = root.get("accounts") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayList(Entry) = .empty;
    for (list.array.items) |one| {
        if (one != .object) continue;
        const entry = try entryOf(arena, one.object) orelse continue;
        const known = for (out.items) |before| {
            if (std.mem.eql(u8, before.account.id, entry.account.id)) break true;
        } else false;
        if (!known) try out.append(arena, entry);
    }
    return out.items;
}

fn entryOf(arena: Allocator, object: ObjectMap) Allocator.Error!?Entry {
    const provider = std.meta.stringToEnum(Provider, textIn(object, "agent") orelse return null) orelse return null;
    const id = textIn(object, "id") orelse return null;
    if (!isIdOf(provider, id)) return null;
    var broken = false;
    const arguments = try textsIn(arena, object, "arguments", &broken);
    const models = try textsIn(arena, object, "models", &broken);
    return .{ .account = .{
        .id = id,
        .agent = provider,
        .name = optionalText(object, "name", &broken),
        .program = optionalText(object, "program", &broken),
        .folder = optionalText(object, "folder", &broken),
        .arguments = arguments,
        .models = models,
        .variables = try variablesIn(arena, object, &broken),
    }, .broken = broken };
}

/// Whether `id` is one of `provider`'s: its name, alone or with a number.
fn isIdOf(provider: Provider, id: []const u8) bool {
    if (!account_mod.isIdSafe(id)) return false;
    return std.mem.eql(u8, id, @tagName(provider)) or numberOf(provider, id) != null;
}

/// The 2 of "claude-2"; null for another agent's id or none.
fn numberOf(provider: Provider, id: []const u8) ?u32 {
    const name = @tagName(provider);
    if (!std.mem.startsWith(u8, id, name) or id.len < name.len + 2 or id[name.len] != '-') return null;
    return std.fmt.parseInt(u32, id[name.len + 1 ..], 10) catch null;
}

fn objectIn(object: ObjectMap, key: []const u8) ?ObjectMap {
    const value = object.get(key) orelse return null;
    return if (value == .object) value.object else null;
}

fn textIn(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

/// A text that may be missing, but not something else.
fn optionalText(object: ObjectMap, key: []const u8, broken: *bool) []const u8 {
    const value = object.get(key) orelse return "";
    if (value == .string) return value.string;
    broken.* = true;
    return "";
}

fn textsIn(arena: Allocator, object: ObjectMap, key: []const u8, broken: *bool) Allocator.Error![]const []const u8 {
    const value = object.get(key) orelse return &.{};
    if (value != .array) {
        broken.* = true;
        return &.{};
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        if (item == .string) try out.append(arena, item.string) else broken.* = true;
    }
    return out.items;
}

fn variablesIn(arena: Allocator, object: ObjectMap, broken: *bool) Allocator.Error![]const Variable {
    const value = object.get("variables") orelse return &.{};
    if (value != .array) {
        broken.* = true;
        return &.{};
    }
    var out: std.ArrayList(Variable) = .empty;
    for (value.array.items) |item| {
        if (item != .object) {
            broken.* = true;
            continue;
        }
        const name = textIn(item.object, "name") orelse "";
        const secret = if (item.object.get("secret")) |said| said != .bool or said.bool else false;
        if (name.len == 0) broken.* = true;
        // A secret has no value here, whoever wrote one.
        try out.append(arena, .{ .name = name, .value = if (secret) "" else optionalText(item.object, "value", broken), .secret = secret });
    }
    return out.items;
}

/// The key of `projects` that is `project`, compared as every list of projects is.
fn keyOf(projects: ObjectMap, project: []const u8) ?[]const u8 {
    for (projects.keys()) |key| if (permissions.samePath(key, project)) return key;
    return null;
}

// ─── An account, ready to start with ─────────────────────────────────────────

/// What `ready` gives: a set-up to start with, or why not, for the field it is about.
pub const Ready = union(enum) {
    set_up: *launch.SetUp,
    problem: Problem,
};

/// **`entry` with its secrets, checked**, so that nothing starts with half of it. The
/// problem's names are `entry`'s. The caller's to `release`.
pub fn ready(allocator: Allocator, io: std.Io, place: Place, entry: Entry) Allocator.Error!Ready {
    if (entry.broken) return .{ .problem = .unreadable };
    var vault: Vault = try .open(allocator);
    defer vault.close();
    const scratch = vault.allocator();
    var account = entry.account;
    account.variables = try withSecrets(scratch, io, place, entry.account);
    if (account_mod.check(account, true)) |problem| return .{ .problem = problem };
    if (try account_mod.lookAtPaths(allocator, io, account, place.home)) |problem| return .{ .problem = problem };
    return .{ .set_up = try launch.SetUp.make(allocator, account, place.home) };
}

/// **Each agent as it is found, with what the person changed about it**: what a door without
/// a project goes by. One that can't be used is as nobody changed it. The caller's to
/// `release`.
pub fn usualOnes(allocator: Allocator, io: std.Io, place: Place) Allocator.Error!launch.InUse {
    var out: launch.InUse = .{};
    errdefer out.release();
    var book = try read(allocator, io, place);
    defer book.deinit();
    for (std.enums.values(Provider)) |provider| if (book.usual(provider)) |entry| switch (try ready(allocator, io, place, entry)) {
        .set_up => |set_up| out.put(provider, set_up),
        .problem => {},
    };
    return out;
}

/// `account`'s variables with the values of its secrets, which are `scratch`'s; the names
/// stay the account's own.
fn withSecrets(scratch: Allocator, io: std.Io, place: Place, account: Account) Allocator.Error![]const Variable {
    const out = try scratch.dupe(Variable, account.variables);
    const needed = for (out) |variable| {
        if (variable.secret) break true;
    } else false;
    if (!needed) return out;
    var condition: Condition = .fine;
    const root = try readSecrets(scratch, io, place, &condition);
    const values = objectIn(root, "values") orelse return out;
    const of_this = objectIn(values, account.id) orelse return out;
    for (out) |*variable| if (variable.secret) {
        variable.value = textIn(of_this, variable.name) orelse "";
    };
    return out;
}

/// The secrets' file, all of it in `scratch` (a `Vault`'s).
fn readSecrets(scratch: Allocator, io: std.Io, place: Place, condition: *Condition) Allocator.Error!ObjectMap {
    const folder = place.folder orelse return .empty;
    const path = try std.fs.path.join(scratch, &.{ folder, secrets_name });
    const bytes = try scratch.alloc(u8, max_file_bytes);
    const text = Dir.cwd().readFile(io, path, bytes) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .empty,
        else => {
            log.warn("{s} is not read: {s}", .{ secrets_name, @errorName(err) });
            condition.* = .unreadable;
            return .empty;
        },
    };
    if (text.len == bytes.len) {
        condition.* = .unreadable;
        return .empty;
    }
    return parseFile(scratch, text, secrets_version_key, condition);
}

/// **Memory that is wiped before it is given back**: everything the secrets' file passes
/// through, for freed memory stays readable.
const Vault = struct {
    parent: Allocator,
    bytes: []u8,
    fixed: std.heap.FixedBufferAllocator,

    /// The file once as it is read, once as it is parsed, once as it is written.
    const size = 6 * max_file_bytes;

    fn open(parent: Allocator) Allocator.Error!Vault {
        const bytes = try parent.alloc(u8, size);
        return .{ .parent = parent, .bytes = bytes, .fixed = .init(bytes) };
    }

    /// The vault stays where it is while this is used.
    fn allocator(self: *Vault) Allocator {
        return self.fixed.allocator();
    }

    fn close(self: *Vault) void {
        std.crypto.secureZero(u8, self.bytes);
        self.parent.free(self.bytes);
    }
};

// ─── Changing ────────────────────────────────────────────────────────────────

pub const WriteError = Allocator.Error || error{
    /// There is no folder for the person's files.
    NoPlace,
    /// `Condition` says why.
    FileNotOurs,
    WriteFailed,
};

/// What a refused change says to a person.
pub fn sentenceOf(err: WriteError, condition: Condition) []const u8 {
    return switch (err) {
        error.OutOfMemory => "This computer has no memory left for that.",
        error.NoPlace => "This computer has no settings folder for zigame, so an account can't be kept.",
        error.FileNotOurs => if (condition == .fine) "zigame can't read the file it would change." else condition.sentence(),
        error.WriteFailed => "zigame could not write to its settings folder. Check that the disk has room and the folder is yours.",
    };
}

var changes: std.atomic.Value(u32) = .init(0);

/// Counts the changes made in this process, for whoever shows the accounts.
pub fn generation() u32 {
    return changes.load(.acquire);
}

var sign_ins: std.atomic.Value(u32) = .init(0);

/// One of them was signed in or out in this process, away from the chat: whoever has a chat
/// open asks its agent again.
pub fn noteSignIn() void {
    _ = sign_ins.fetchAdd(1, .acq_rel);
}

/// Counts them (`noteSignIn`).
pub fn signInCount() u32 {
    return sign_ins.load(.acquire);
}

/// What `save` did.
pub const Saved = union(enum) {
    /// It is kept under this id, the caller's to free.
    done: []u8,
    /// Nothing was written.
    problem: Problem,
};

/// **Keep `account`**: a new one without an id, one that is there with its own. A secret
/// with no value keeps the one it has. The problem's names are `account`'s.
pub fn save(allocator: Allocator, io: std.Io, place: Place, account: Account) WriteError!Saved {
    var files: Files = undefined;
    try files.open(allocator, io, place);
    defer files.close();
    const arena = files.arena.allocator();
    if (account_mod.check(account, false)) |problem| return .{ .problem = problem };
    if (try account_mod.lookAtPaths(allocator, io, account, place.home)) |problem| return .{ .problem = problem };
    const entries = try entriesOf(arena, files.root);
    const name = std.mem.trim(u8, account.name, " \t");
    for (entries) |other| {
        if (other.account.agent != account.agent or std.mem.eql(u8, other.account.id, account.id)) continue;
        if (name.len > 0 and std.ascii.eqlIgnoreCase(other.account.name, name)) return .{ .problem = .name_taken };
    }
    if (account.isUsual() and account.id.len > 0 and isUnchanged(account)) {
        // As it is found again.
        const out = try allocator.dupe(u8, account.id);
        errdefer allocator.free(out);
        try files.forget(account.id);
        return .{ .done = out };
    }
    const id = if (account.id.len > 0) account.id else try files.takeId(account.agent);
    if (try files.putSecrets(id, account.variables)) |missing| return .{ .problem = .{ .variable_no_value = missing } };
    try files.putAccount(id, name, account);
    const out = try allocator.dupe(u8, id);
    errdefer allocator.free(out);
    // The secrets first: an account is never there without them.
    try files.writeSecrets();
    try files.writeAccounts();
    return .{ .done = out };
}

/// Whether nothing in `account` differs from the agent as it is found.
fn isUnchanged(account: Account) bool {
    return account.name.len == 0 and account.program.len == 0 and account.folder.len == 0 and
        account.arguments.len == 0 and account.variables.len == 0 and account.models.len == 0;
}

/// **Forget the account `id`**: the entry and its secrets, never its folder. A project that
/// used it is told so by name.
pub fn remove(allocator: Allocator, io: std.Io, place: Place, id: []const u8) WriteError!void {
    var files: Files = undefined;
    try files.open(allocator, io, place);
    defer files.close();
    try files.forget(id);
}

/// **The person chose `id` for `provider` in `project`**: from here on for it, and for the
/// next project that has no conversation yet.
pub fn choose(allocator: Allocator, io: std.Io, place: Place, project: []const u8, provider: Provider, id: []const u8) WriteError!void {
    var files: Files = undefined;
    try files.open(allocator, io, place);
    defer files.close();
    try files.putChoice(project, provider, id);
    const last = try files.objectAt(&files.root, "last");
    try last.put(files.arena.allocator(), @tagName(provider), .{ .string = id });
    try files.writeAccounts();
}

/// **`project` has a conversation of `id`'s now**, which no file of the project can say by
/// itself (`Choice.unsure`). What the person chose for it stays.
pub fn remember(allocator: Allocator, io: std.Io, place: Place, project: []const u8, provider: Provider, id: []const u8) WriteError!void {
    var files: Files = undefined;
    try files.open(allocator, io, place);
    defer files.close();
    if (objectIn(files.root, "projects")) |projects| if (keyOf(projects, project)) |key| {
        const chosen = projects.get(key).?;
        if (chosen == .object and textIn(chosen.object, @tagName(provider)) != null) return;
    };
    try files.putChoice(project, provider, id);
    try files.writeAccounts();
}

/// Both files, read under the lock, for one change.
const Files = struct {
    io: std.Io,
    folder: []const u8,
    lock: ?std.Io.File,
    /// What `agents.json` becomes.
    arena: std.heap.ArenaAllocator,
    root: ObjectMap,
    /// What the secrets' file becomes, all of it in `vault`.
    vault: Vault,
    secrets: ObjectMap,

    /// In place: the lists in both trees keep the address of what they are made in.
    fn open(self: *Files, allocator: Allocator, io: std.Io, place: Place) WriteError!void {
        self.io = io;
        self.folder = place.folder orelse return error.NoPlace;
        Dir.cwd().createDirPath(io, self.folder) catch |err| return failed("the settings folder", err);
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.lock = try takeLock(arena, io, self.folder);
        errdefer if (self.lock) |file| file.close(io);
        try self.clearStaged();

        const path = try std.fs.path.join(arena, &.{ self.folder, file_name });
        var condition: Condition = .fine;
        self.root = if (Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes))) |text|
            try parseFile(arena, text, version_key, &condition)
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => .empty,
            else => return error.FileNotOurs,
        };
        self.vault = try .open(allocator);
        errdefer self.vault.close();
        self.secrets = try readSecrets(self.vault.allocator(), io, place, &condition);
        if (condition != .fine) return error.FileNotOurs;
    }

    fn close(self: *Files) void {
        self.vault.close();
        if (self.lock) |file| file.close(self.io);
        self.arena.deinit();
    }

    /// Waits for another window that is just writing. A folder of a kind that knows no
    /// locks has none.
    fn takeLock(arena: Allocator, io: std.Io, folder: []const u8) WriteError!?std.Io.File {
        const path = try std.fs.path.join(arena, &.{ folder, lock_name });
        return shared_file.create(.cwd(), io, path, .{ .lock = .exclusive }) catch |err| switch (err) {
            error.FileLocksUnsupported => null,
            else => return failed(lock_name, err),
        };
    }

    fn failed(what: []const u8, err: anyerror) WriteError {
        log.warn("{s} is not written: {s}", .{ what, @errorName(err) });
        return error.WriteFailed;
    }

    /// The object under `key`, made when there is none (or something else).
    fn objectAt(self: *Files, parent: *ObjectMap, key: []const u8) Allocator.Error!*ObjectMap {
        return objectAtIn(self.arena.allocator(), parent, key);
    }

    fn objectAtIn(allocator: Allocator, parent: *ObjectMap, key: []const u8) Allocator.Error!*ObjectMap {
        const slot = try parent.getOrPut(allocator, key);
        if (!slot.found_existing or slot.value_ptr.* != .object) slot.value_ptr.* = .{ .object = .empty };
        return &slot.value_ptr.object;
    }

    /// The list under `key`, made when there is none.
    fn arrayAt(self: *Files, key: []const u8) Allocator.Error!*std.json.Array {
        const slot = try self.root.getOrPut(self.arena.allocator(), key);
        if (!slot.found_existing or slot.value_ptr.* != .array) slot.value_ptr.* = .{ .array = .init(self.arena.allocator()) };
        return &slot.value_ptr.array;
    }

    /// An id nobody ever had: past the file's own count, and past every id that is anywhere
    /// in it, for a person may have written there.
    fn takeId(self: *Files, provider: Provider) Allocator.Error![]const u8 {
        const arena = self.arena.allocator();
        const name = @tagName(provider);
        const next = try self.objectAt(&self.root, "next");
        var number: u32 = 2;
        if (next.get(name)) |said| if (said == .integer and said.integer > number and said.integer < std.math.maxInt(u32)) {
            number = @intCast(said.integer);
        };
        for ([_][]const u8{ "accounts", "removed" }) |key| if (self.root.get(key)) |list| if (list == .array) for (list.array.items) |one| {
            if (one == .object) number = past(number, provider, textIn(one.object, "id"));
        };
        if (objectIn(self.root, "projects")) |projects| for (projects.values()) |chosen| {
            if (chosen == .object) number = past(number, provider, textIn(chosen.object, name));
        };
        if (objectIn(self.secrets, "values")) |values| for (values.keys()) |id| {
            number = past(number, provider, id);
        };
        try next.put(arena, name, .{ .integer = @as(i64, number) + 1 });
        return std.fmt.allocPrint(arena, "{s}-{d}", .{ name, number });
    }

    fn past(number: u32, provider: Provider, id: ?[]const u8) u32 {
        const used = numberOf(provider, id orelse return number) orelse return number;
        return @max(number, used +| 1);
    }

    /// `account`'s entry, over the one there is: what this zigame does not know stays.
    fn putAccount(self: *Files, id: []const u8, name: []const u8, account: Account) Allocator.Error!void {
        const arena = self.arena.allocator();
        const list = try self.arrayAt("accounts");
        const at = indexOf(list.*, id) orelse at: {
            try list.append(.{ .object = .empty });
            break :at list.items.len - 1;
        };
        const entry = &list.items[at].object;
        const before = entry.get("variables");
        try entry.put(arena, "id", .{ .string = id });
        try entry.put(arena, "agent", .{ .string = @tagName(account.agent) });
        try entry.put(arena, "name", .{ .string = name });
        try entry.put(arena, "program", .{ .string = account.program });
        try entry.put(arena, "folder", .{ .string = account.folder });
        try entry.put(arena, "arguments", try textsValue(arena, account.arguments));
        try entry.put(arena, "models", try textsValue(arena, account.models));
        var variables: std.json.Array = .init(arena);
        for (account.variables) |variable| {
            var object: ObjectMap = if (before) |old| variableIn(old, variable.name) orelse .empty else .empty;
            try object.put(arena, "name", .{ .string = variable.name });
            _ = object.orderedRemove("value");
            _ = object.orderedRemove("secret");
            if (variable.secret) try object.put(arena, "secret", .{ .bool = true }) else try object.put(arena, "value", .{ .string = variable.value });
            try variables.append(.{ .object = object });
        }
        try entry.put(arena, "variables", .{ .array = variables });
    }

    fn variableIn(list: Value, name: []const u8) ?ObjectMap {
        if (list != .array) return null;
        for (list.array.items) |one| if (one == .object) if (textIn(one.object, "name")) |its_name| {
            if (std.mem.eql(u8, its_name, name)) return one.object;
        };
        return null;
    }

    fn textsValue(arena: Allocator, texts: []const []const u8) Allocator.Error!Value {
        var out: std.json.Array = .init(arena);
        for (texts) |text| try out.append(.{ .string = text });
        return .{ .array = out };
    }

    fn indexOf(list: std.json.Array, id: []const u8) ?usize {
        for (list.items, 0..) |one, index| if (one == .object) if (textIn(one.object, "id")) |its_id| {
            if (std.mem.eql(u8, its_id, id)) return index;
        };
        return null;
    }

    fn dropAccount(self: *Files, id: []const u8) Allocator.Error!void {
        const arena = self.arena.allocator();
        const list = try self.arrayAt("accounts");
        const at = indexOf(list.*, id) orelse return;
        const name = textIn(list.items[at].object, "name") orelse "";
        _ = list.orderedRemove(at);
        // The next new project does not begin with one that is gone.
        if (self.root.getPtr("last")) |last| if (last.* == .object) for (std.enums.values(Provider)) |provider| {
            const chosen = textIn(last.object, @tagName(provider)) orelse continue;
            if (std.mem.eql(u8, chosen, id)) _ = last.object.orderedRemove(@tagName(provider));
        };
        // Without the person's changes the usual one is there still.
        if (std.meta.stringToEnum(Provider, id) != null) return;
        var gone: ObjectMap = .empty;
        try gone.put(arena, "id", .{ .string = id });
        try gone.put(arena, "name", .{ .string = name });
        const removed = try self.arrayAt("removed");
        try removed.append(.{ .object = gone });
    }

    fn putChoice(self: *Files, project: []const u8, provider: Provider, id: []const u8) Allocator.Error!void {
        const projects = try self.objectAt(&self.root, "projects");
        const chosen = try self.objectAt(projects, keyOf(projects.*, project) orelse project);
        try chosen.put(self.arena.allocator(), @tagName(provider), .{ .string = id });
    }

    /// The secrets of `variables` under `id`: a new value, else the one that is there. The
    /// name of the first that has neither.
    fn putSecrets(self: *Files, id: []const u8, variables: []const Variable) Allocator.Error!?[]const u8 {
        const scratch = self.vault.allocator();
        const before: ObjectMap = if (objectIn(self.secrets, "values")) |values| objectIn(values, id) orelse .empty else .empty;
        var after: ObjectMap = .empty;
        for (variables) |variable| if (variable.secret) {
            const value = if (variable.value.len > 0) variable.value else textIn(before, variable.name) orelse return variable.name;
            try after.put(scratch, variable.name, .{ .string = value });
        };
        if (after.count() == 0) {
            _ = self.dropSecrets(id);
            return null;
        }
        const values = try objectAtIn(scratch, &self.secrets, "values");
        try values.put(scratch, id, .{ .object = after });
        return null;
    }

    /// Both files without `id`. **The secrets first**: where the second file can't be written
    /// the account is still there and can be removed again, and no key stays behind of one
    /// that nobody sees any more.
    fn forget(self: *Files, id: []const u8) WriteError!void {
        if (self.dropSecrets(id)) try self.writeSecrets();
        try self.dropAccount(id);
        try self.writeAccounts();
    }

    /// True when there were some.
    fn dropSecrets(self: *Files, id: []const u8) bool {
        const values = self.secrets.getPtr("values") orelse return false;
        return values.* == .object and values.object.orderedRemove(id);
    }

    fn writeAccounts(self: *Files) WriteError!void {
        const arena = self.arena.allocator();
        try self.root.put(arena, version_key, .{ .integer = format_version });
        const text = try std.json.Stringify.valueAlloc(arena, Value{ .object = self.root }, .{ .whitespace = .indent_2 });
        // A person may have left a key among the variables that are no secret.
        try self.replace(file_name, text, private_file);
        _ = changes.fetchAdd(1, .acq_rel);
    }

    /// The file is made only for a secret, and then the person's alone from its first byte.
    fn writeSecrets(self: *Files) WriteError!void {
        if (self.secrets.count() == 0) return;
        const scratch = self.vault.allocator();
        try self.secrets.put(scratch, secrets_version_key, .{ .integer = format_version });
        const text = try std.json.Stringify.valueAlloc(scratch, Value{ .object = self.secrets }, .{ .whitespace = .indent_2 });
        try self.replace(secrets_name, text, private_file);
    }

    /// A new file, then swapped in. The new one always has the same name, so what a zigame
    /// that was ended in the middle left behind is known and goes (`open`): it may hold
    /// every secret there is.
    fn replace(self: *Files, name: []const u8, text: []const u8, mode: std.Io.File.Permissions) WriteError!void {
        const io = self.io;
        const arena = self.arena.allocator();
        const path = try std.fs.path.join(arena, &.{ self.folder, name });
        const staged = try std.mem.concat(arena, u8, &.{ path, staged_suffix });
        errdefer Dir.cwd().deleteFile(io, staged) catch {}; // it is taken away before the next change
        {
            const file = Dir.cwd().createFile(io, staged, .{ .exclusive = true, .permissions = mode }) catch |err| return failed(name, err);
            defer file.close(io);
            var writer = file.writer(io, &.{});
            writer.interface.writeAll(text) catch |err| return failed(name, writer.err orelse err);
            writer.interface.flush() catch |err| return failed(name, writer.err orelse err);
        }
        var tries: held_file.Tries = .{};
        while (true) {
            Dir.cwd().rename(staged, Dir.cwd(), path, io) catch |err| if (tries.again(io, err)) continue else return failed(name, err);
            return;
        }
    }

    /// What a zigame that was ended while it wrote left behind. Under the lock: nobody else
    /// is writing.
    fn clearStaged(self: *Files) Allocator.Error!void {
        for ([_][]const u8{ secrets_name, file_name }) |name| {
            const path = try std.fs.path.join(self.arena.allocator(), &.{ self.folder, name });
            const staged = try std.mem.concat(self.arena.allocator(), u8, &.{ path, staged_suffix });
            Dir.cwd().deleteFile(self.io, staged) catch |err| if (err != error.FileNotFound) log.warn("a half-written file of the accounts stays: {s}", .{@errorName(err)});
        }
    }
};

test {
    _ = @import("accounts_tests.zig");
}
