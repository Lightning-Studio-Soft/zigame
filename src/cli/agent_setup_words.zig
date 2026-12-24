//! The words after `zigame agent-setup <agent> <action>`, for the actions about an account:
//! its fields, which one is meant, which way in. Read here and not with the command line's
//! other options, for a variable may have any name and a value may be anything.
const std = @import("std");
const account_mod = @import("../agent/account.zig");

const Allocator = std.mem.Allocator;

/// What `zigame agent-setup <agent>` may do.
pub const Action = enum {
    install,
    @"sign-in",
    @"sign-out",
    /// Every account and how it stands; with no agent before it.
    accounts,
    add,
    change,
    remove,
    use,

    /// Whether words of its own follow.
    pub fn takesWords(self: Action) bool {
        return self != .install;
    }
};

/// One `--variable` or `--secret`.
pub const Given = struct {
    name: []const u8,
    /// Null for a secret: it is asked for, never typed on the command line.
    value: ?[]const u8,
};

pub const Words = struct {
    json: bool = false,
    account: ?[]const u8 = null,
    way: ?[]const u8 = null,
    /// `use`: the project's folder.
    project: ?[]const u8 = null,
    name: ?[]const u8 = null,
    program: ?[]const u8 = null,
    folder: ?[]const u8 = null,
    /// All of them on one line, as a person writes them.
    arguments: ?[]const u8 = null,
    variables: []const Given = &.{},
    models: []const []const u8 = &.{},
    /// Names of variables, and models, that go.
    without: []const []const u8 = &.{},
};

/// What `read` gives.
pub const Read = union(enum) {
    words: Words,
    /// Why not, a sentence.
    wrong: []const u8,
};

const Option = enum { json, account, way, project, name, program, folder, arguments, variable, secret, model, without };

fn takes(action: Action, option: Option) bool {
    return switch (option) {
        .json => action == .accounts,
        .account => switch (action) {
            .@"sign-in", .@"sign-out", .change, .remove, .use => true,
            .install, .accounts, .add => false,
        },
        .way => action == .@"sign-in",
        .project => action == .use,
        .name, .program, .folder, .arguments, .variable, .secret, .model => action == .add or action == .change,
        .without => action == .change,
    };
}

/// **Read `words` for `action`**, into `arena`; the texts stay the caller's.
pub fn read(arena: Allocator, action: Action, words: []const []const u8) Allocator.Error!Read {
    var out: Words = .{};
    var variables: std.ArrayList(Given) = .empty;
    var models: std.ArrayList([]const u8) = .empty;
    var without: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < words.len) : (index += 1) {
        const word = words[index];
        if (!std.mem.startsWith(u8, word, "--")) return .{ .wrong = try std.fmt.allocPrint(arena, "\"{s}\" is not expected here. An account is named with --account.", .{word}) };
        const typed = word[2..];
        const equals = std.mem.indexOfScalar(u8, typed, '=');
        const option_name = typed[0 .. equals orelse typed.len];
        const option = std.meta.stringToEnum(Option, option_name) orelse return .{ .wrong = try std.fmt.allocPrint(arena, "agent-setup knows no --{s}.", .{option_name}) };
        if (!takes(action, option)) return .{ .wrong = try std.fmt.allocPrint(arena, "{s} takes no --{s}.", .{ @tagName(action), option_name }) };
        if (option == .json) {
            out.json = true;
            continue;
        }
        const value = if (equals) |at| typed[at + 1 ..] else blk: {
            index += 1;
            if (index >= words.len) return .{ .wrong = try std.fmt.allocPrint(arena, "--{s} needs something after it.", .{option_name}) };
            break :blk words[index];
        };
        switch (option) {
            .json => unreachable,
            .account => out.account = value,
            .way => out.way = value,
            .project => out.project = value,
            .name => out.name = value,
            .program => out.program = value,
            .folder => out.folder = value,
            .arguments => out.arguments = value,
            .variable => {
                const at = std.mem.indexOfScalar(u8, value, '=') orelse return .{ .wrong = try std.fmt.allocPrint(arena, "Write --variable {s}=its-value, or --secret {s} for one that nobody may read back.", .{ value, value }) };
                try variables.append(arena, .{ .name = value[0..at], .value = value[at + 1 ..] });
            },
            .secret => {
                // Its value would stand in the shell's history. The name alone is said back.
                if (std.mem.indexOfScalar(u8, value, '=')) |at| return .{ .wrong = try std.fmt.allocPrint(arena, "Write --secret {s} without its value: zigame asks for it, so it never stands on a command line.", .{value[0..at]}) };
                try variables.append(arena, .{ .name = value, .value = null });
            },
            .model => try models.append(arena, value),
            .without => try without.append(arena, value),
        }
    }
    out.variables = variables.items;
    out.models = models.items;
    out.without = without.items;
    return .{ .words = out };
}

/// **`base` with what `words` say of it**, in `arena`. A secret's value is still "" (null
/// `Given.value`): the command asks for it. Null when the arguments' line has a quotation
/// mark without its other half.
pub fn accountFrom(arena: Allocator, base: account_mod.Account, words: Words) Allocator.Error!?account_mod.Account {
    var out = base;
    if (words.name) |name| out.name = name;
    if (words.program) |path| out.program = path;
    if (words.folder) |path| out.folder = path;
    if (words.arguments) |line| out.arguments = account_mod.splitArguments(arena, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpenQuote => return null,
    };
    var variables: std.ArrayList(account_mod.Variable) = .empty;
    for (base.variables) |variable| {
        if (names(words.without, variable.name)) continue;
        const again = for (words.variables) |given| {
            if (account_mod.sameVariable(given.name, variable.name)) break true;
        } else false;
        if (!again) try variables.append(arena, variable);
    }
    for (words.variables) |given| try variables.append(arena, .{ .name = given.name, .value = given.value orelse "", .secret = given.value == null });
    out.variables = variables.items;
    var models: std.ArrayList([]const u8) = .empty;
    for (base.models) |model| if (!names(words.without, model) and !names(words.models, model)) try models.append(arena, model);
    try models.appendSlice(arena, words.models);
    out.models = models.items;
    return out;
}

fn names(list: []const []const u8, name: []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

test {
    _ = @import("agent_setup_words_tests.zig");
}
