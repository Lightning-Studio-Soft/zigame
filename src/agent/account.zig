//! **One set-up of a coding agent**, as a person makes it: which program, which folder it
//! keeps its settings, sign-in and conversations in, what it is started with. The person
//! calls it an account. Without one the agent runs as it is found (`setup.zig`).
//!
//! This file is what an account may hold and why a field is refused, in words for that
//! field; `accounts.zig` keeps them, `launch.zig` starts an agent with one. Nothing here
//! starts, writes or reads a secret from disk.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const manifest_name = @import("../project/manifest.zig").file_name;
const models_mod = @import("models.zig");
const secret_words = @import("../util/secret_words.zig");

const Allocator = std.mem.Allocator;
const Provider = api.Provider;

const is_windows = builtin.os.tag == .windows;

pub const max_name = 40;
pub const max_path = 1024;
pub const max_arguments = 32;
pub const max_variables = 32;
pub const max_models = 16;
pub const max_variable_name = 128;
/// Longer than a key or a token of any maker's; a certificate goes into a file.
pub const max_value = 4096;

/// One variable the program is given.
pub const Variable = struct {
    name: []const u8,
    /// "" for a secret whose value has not been read (`accounts.zig` keeps it apart).
    value: []const u8 = "",
    secret: bool = false,
};

/// **A set-up.** Its strings are whoever made it's.
pub const Account = struct {
    /// zigame's own name for it, never shown: "claude-2". The agent's bare name is the
    /// usual one, changed.
    id: []const u8 = "",
    agent: Provider,
    name: []const u8 = "",
    /// The program's full path; "" is the one that is found.
    program: []const u8 = "",
    /// Its folder; "" is the agent's usual one. A `~` at its start is the home folder.
    folder: []const u8 = "",
    arguments: []const []const u8 = &.{},
    variables: []const Variable = &.{},
    /// Models by name, beside those the program lists.
    models: []const []const u8 = &.{},

    /// Whether this is the agent as it was found, changed by the person.
    pub fn isUsual(self: Account) bool {
        return isUsualId(self.agent, self.id);
    }
};

/// Whether `id` is `provider`'s usual set-up. A new account has no id yet, and is none.
pub fn isUsualId(provider: Provider, id: []const u8) bool {
    return std.mem.eql(u8, id, @tagName(provider));
}

/// Whether `id` can be one of zigame's own: it goes into the name of a file.
pub fn isIdSafe(id: []const u8) bool {
    if (id.len == 0 or id.len > 32) return false;
    for (id) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-') return false;
    return true;
}

/// The variable that tells `provider`'s program where its folder is; null for one that
/// has none, and for which there is no such field.
pub fn folderVariable(provider: Provider) ?[]const u8 {
    return switch (provider) {
        // Outside: https://code.claude.com/docs/en/env-vars, checked 2026-12-23
        .claude => "CLAUDE_CONFIG_DIR",
        // Outside: https://developers.openai.com/codex/auth, checked 2026-12-23
        .codex => "CODEX_HOME",
        .gemini, .antigravity => null,
    };
}

/// Where that folder is without the variable, under the home folder.
pub fn usualFolder(provider: Provider) []const u8 {
    return switch (provider) {
        .claude => ".claude",
        .codex => ".codex",
        .gemini, .antigravity => ".gemini",
    };
}

// ─── What is refused, and why ────────────────────────────────────────────────

/// The fields of the form, for the line under the one that is wrong.
pub const Field = enum { name, program, folder, arguments, variables, models };

/// What is wrong with a field.
pub const Problem = union(enum) {
    /// Its entry in the file is damaged (`accounts.Entry.broken`).
    unreadable,
    name_empty,
    name_long,
    name_taken,
    program_not_whole,
    program_missing,
    program_is_folder,
    program_not_runnable,
    folder_none_here: Provider,
    folder_not_whole,
    folder_is_file,
    folder_closed,
    /// `isInProject`.
    folder_in_project,
    /// `isSameAgain`.
    nothing_own: Provider,
    argument_open_quote,
    argument_ours: []const u8,
    argument_needs_dash: []const u8,
    argument_ends_options,
    argument_address,
    arguments_many,
    variable_address: []const u8,
    variable_name: []const u8,
    variable_folder: []const u8,
    variable_home: []const u8,
    variable_ours: []const u8,
    variable_twice: []const u8,
    variable_value: []const u8,
    variable_no_value: []const u8,
    variables_many,
    model_name: []const u8,
    models_many,

    /// The field it is about.
    pub fn field(self: Problem) Field {
        return switch (self) {
            .unreadable, .name_empty, .name_long, .name_taken => .name,
            .program_not_whole, .program_missing, .program_is_folder, .program_not_runnable => .program,
            .folder_none_here, .folder_not_whole, .folder_is_file, .folder_closed, .folder_in_project => .folder,
            .nothing_own => |provider| if (folderVariable(provider) != null) .folder else .variables,
            .argument_open_quote, .argument_ours, .argument_needs_dash, .argument_ends_options, .argument_address, .arguments_many => .arguments,
            .variable_address, .variable_name, .variable_folder, .variable_home, .variable_ours, .variable_twice, .variable_value, .variable_no_value, .variables_many => .variables,
            .model_name, .models_many => .models,
        };
    }

    /// The line under the field. Never a value: a variable is named, nothing more.
    pub fn sentence(self: Problem, buffer: []u8) []const u8 {
        return switch (self) {
            .unreadable => "zigame can't read this account's entry in agents.json. Fill it in again, or remove it.",
            .name_empty => "Give it a name you will know it by, like Work.",
            .name_long => "That name is too long: 40 letters at most.",
            .name_taken => "Another account of this agent has that name.",
            .program_not_whole => "Write the whole path, from the drive or the first slash.",
            .program_missing => "There is no file at that path.",
            .program_is_folder => "That is a folder. Name the program in it.",
            .program_not_runnable => "That file is not a program this computer may start.",
            .folder_none_here => |provider| switch (provider) {
                .antigravity => "Antigravity CLI always uses the same folder, so it can't be chosen here.",
                else => "This agent always uses the same folder, so it can't be chosen here.",
            },
            .folder_not_whole => "Write the whole path, or begin with ~ for your home folder.",
            .folder_is_file => "That is a file. Name a folder.",
            .folder_closed => "zigame can't read that folder. Check whose it is.",
            .folder_in_project => "That is in a project, whose history would keep your sign-in too. Name a folder outside it.",
            .nothing_own => |provider| if (folderVariable(provider) != null)
                words(buffer, "With nothing of its own it would be the same account again. A folder like ~/{s}-work gives it a sign-in of its own.", .{usualFolder(provider)}, "Give it a folder of its own.")
            else
                "With nothing of its own it would be the same account again. Give it a variable, like one with a key, or a program.",
            .argument_open_quote => "A quotation mark is missing its other half.",
            .argument_ours => |name| words(buffer, "zigame sets {s} itself, so it can't stand here.", .{name}, "zigame sets that itself."),
            .argument_needs_dash => |name| words(buffer, "\"{s}\" belongs to no option before it. Options begin with a dash.", .{name}, "Options begin with a dash."),
            .argument_ends_options => "Leave \"--\" out: it ends the options, and zigame adds its own after yours.",
            .argument_address => "Put your gateway's address in place of " ++ example_address ++ ".",
            .variable_address => |name| words(buffer, "{s} needs an address after the https://.", .{name}, "Write the whole address."),
            .arguments_many => "That is more than zigame passes on: 32 at most.",
            .variable_name => |name| if (name.len == 0) "A variable needs a name." else words(buffer, "\"{s}\" can't be a variable's name: letters, digits and _ only.", .{name}, "Letters, digits and _ only."),
            .variable_folder => |name| words(buffer, "{s} belongs in the field \"Config folder\".", .{name}, "That belongs in the field \"Config folder\"."),
            .variable_home => |name| words(buffer, "zigame leaves {s} alone: without it an agent loses your sign-in. Use \"Config folder\".", .{name}, "Use the field \"Config folder\"."),
            .variable_ours => |name| words(buffer, "zigame sets {s} itself.", .{name}, "zigame sets that itself."),
            .variable_twice => |name| words(buffer, "{s} is here twice.", .{name}, "One is here twice."),
            .variable_value => |name| words(buffer, "The value of {s} is too long or has a line break.", .{name}, "A value is too long or has a line break."),
            .variable_no_value => |name| words(buffer, "The secret value of {s} is not on this computer. Enter it again.", .{name}, "A secret value is not on this computer. Enter it again."),
            .variables_many => "That is more than zigame passes on: 32 at most.",
            .model_name => |name| words(buffer, "\"{s}\" can't be a model's name.", .{name}, "That can't be a model's name."),
            .models_many => "That is more than the picker shows: 16 at most.",
        };
    }
};

/// The longest sentence of `Problem` for names as long as zigame takes them.
pub const max_sentence = 320;

fn words(buffer: []u8, comptime format: []const u8, args: anytype, comptime short: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, format, args) catch short;
}

/// **What is wrong with `account`**, or null: everything that can be told without
/// looking at the disk (`lookAtPaths`). A secret without its value is one
/// (`secrets_known`: false while the form shows an account whose values it never read).
pub fn check(account: Account, secrets_known: bool) ?Problem {
    const name = std.mem.trim(u8, account.name, " \t");
    if (!account.isUsual() and name.len == 0) return .name_empty;
    const letters = std.unicode.utf8CountCodepoints(name) catch return .name_empty;
    if (letters > max_name) return .name_long;
    if (account.program.len > 0) {
        const bare = isHomePath(account.program);
        if (!bare and !std.fs.path.isAbsolute(account.program)) return .program_not_whole;
    }
    if (account.folder.len > 0) {
        if (folderVariable(account.agent) == null) return .{ .folder_none_here = account.agent };
        if (!isHomePath(account.folder) and !std.fs.path.isAbsolute(account.folder)) return .folder_not_whole;
        if (account.folder.len > max_path) return .folder_not_whole;
    }
    if (account.program.len > max_path) return .program_not_whole;
    if (checkArguments(account.agent, account.arguments)) |problem| return problem;
    if (account.variables.len > max_variables) return .variables_many;
    for (account.variables, 0..) |variable, index| {
        if (checkVariable(variable)) |problem| return problem;
        if (variable.secret and secrets_known and variable.value.len == 0) return .{ .variable_no_value = variable.name };
        for (account.variables[0..index]) |before| if (sameVariable(before.name, variable.name)) return .{ .variable_twice = variable.name };
    }
    if (account.models.len > max_models) return .models_many;
    for (account.models) |model| if (!models_mod.isFlagSafe(model)) return .{ .model_name = model };
    return null;
}

/// The address that stands in a form until the person writes their own over it (`ways.zig`).
pub const example_address = "https://gateway.example.com/v1";

/// **What is still missing in `account` as somebody just filled it in**, or null. Not asked
/// of one that is on disk: it starts as it is.
pub fn checkFilledIn(account: Account) ?Problem {
    if (check(account, false)) |problem| return problem;
    if (isSameAgain(account)) return .{ .nothing_own = account.agent };
    for (account.arguments) |argument| if (std.mem.indexOf(u8, argument, example_address) != null) return .argument_address;
    for (account.variables) |variable| if (std.mem.eql(u8, std.mem.trim(u8, variable.value, " "), "https://")) return .{ .variable_address = variable.name };
    return null;
}

/// Whether `account` changes nothing about how its agent starts: the same folder, the same
/// sign-in, under a second name. Whoever adds one meant something else.
pub fn isSameAgain(account: Account) bool {
    return !account.isUsual() and account.folder.len == 0 and account.program.len == 0 and account.arguments.len == 0 and account.variables.len == 0;
}

/// Whether a variable of this name holds a key, a token or a password, as far as its name
/// says so. A number of tokens (`MAX_THINKING_TOKENS`) is none.
pub fn looksSecret(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| for ([_][]const u8{ "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD" }) |word| {
        if (std.ascii.endsWithIgnoreCase(part, word)) return true;
    };
    return false;
}

/// Whether two names are one variable: on Windows whatever their case.
pub fn sameVariable(left: []const u8, right: []const u8) bool {
    return if (is_windows) std.ascii.eqlIgnoreCase(left, right) else std.mem.eql(u8, left, right);
}

/// Variables that zigame gives a value of its own at a start, and those another program
/// uses to tell a session it is its child (`launch.outer_session`).
const our_variables = [_][]const u8{ "ZIGAME_HOOKS_TOKEN", "ZIGAME_LANE_TOKEN", "CLAUDECODE" };

fn checkVariable(variable: Variable) ?Problem {
    const name = variable.name;
    if (name.len == 0 or name.len > max_variable_name or std.ascii.isDigit(name[0])) return .{ .variable_name = name };
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return .{ .variable_name = name };
    for (std.enums.values(Provider)) |provider| if (folderVariable(provider)) |ours| {
        // One place for the folder: whose conversation it is hangs on it.
        if (std.ascii.eqlIgnoreCase(name, ours)) return .{ .variable_folder = name };
    };
    for ([_][]const u8{ "HOME", "USERPROFILE" }) |home| if (std.ascii.eqlIgnoreCase(name, home)) return .{ .variable_home = name };
    for (our_variables) |ours| if (std.ascii.eqlIgnoreCase(name, ours)) return .{ .variable_ours = name };
    if (std.ascii.startsWithIgnoreCase(name, "ZIGAME_")) return .{ .variable_ours = name };
    if (variable.value.len > max_value) return .{ .variable_value = name };
    for (variable.value) |byte| if (byte == 0 or byte == '\n' or byte == '\r') return .{ .variable_value = name };
    return null;
}

/// **Whether `account`'s program works without its maker's sign-in and does not know it**:
/// `codex login status` answers for OpenAI's own alone, whatever provider the arguments
/// name. Claude Code and Antigravity CLI count a key, a gateway and a cloud themselves
/// (2.1.357 and 1.6.3, asked on 2026-12-23).
pub fn bringsSignIn(account: Account) bool {
    if (account.agent == .codex) for (account.arguments, 0..) |argument, index| {
        const key = codexKey(argument, if (index + 1 < account.arguments.len) account.arguments[index + 1] else "") orelse continue;
        if (std.mem.eql(u8, key, "model_provider")) return true;
    };
    return false;
}

/// **The variables that decide who pays**, and where it is sent. Claude Code takes each of
/// these before the sign-in in its folder; Codex its two. Where this computer's own hold one,
/// it does not reach an account that has a sign-in or a payer of its own (`launch.environ`):
/// the wrong one would pay, or a person's key would go to a company's gateway.
pub fn payers(provider: Provider) []const []const u8 {
    return switch (provider) {
        // Outside: https://code.claude.com/docs/en/authentication (precedence) and
        // https://code.claude.com/docs/en/env-vars, checked 2026-12-23
        .claude => &.{
            "ANTHROPIC_API_KEY",               "ANTHROPIC_AUTH_TOKEN",          "ANTHROPIC_BASE_URL",                     "ANTHROPIC_CUSTOM_HEADERS",
            "ANTHROPIC_PROFILE",               "ANTHROPIC_FEDERATION_RULE_ID",  "ANTHROPIC_ORGANIZATION_ID",              "CLAUDE_CODE_OAUTH_TOKEN",
            "CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "CLAUDE_CODE_USE_BEDROCK",       "CLAUDE_CODE_USE_MANTLE",                 "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY",         "CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
        },
        // Its source, `login/src/auth/manager.rs`.
        .codex => &.{ "CODEX_API_KEY", "CODEX_ACCESS_TOKEN" },
        // One folder and one sign-in for every account; a variable of the account's own is
        // over the computer's.
        .gemini, .antigravity => &.{},
    };
}

/// Whether one of `account`'s own variables says who pays.
pub fn bringsPayer(account: Account) bool {
    for (account.variables) |variable| for (payers(account.agent)) |payer| if (sameVariable(variable.name, payer)) return true;
    return false;
}

/// Whether a value this short can't be hidden where a program prints it.
pub fn isTooShortToHide(variable: Variable) bool {
    return variable.secret and variable.value.len > 0 and variable.value.len < secret_words.least_len;
}

// ─── Arguments ───────────────────────────────────────────────────────────────

/// **The arguments zigame gives each program itself**: with another value the chat could
/// not read the answer, or would say it asks while the program does not.
fn ourArguments(provider: Provider) []const []const u8 {
    return switch (provider) {
        .claude => &.{
            "-p",                             "--print",                              "--input-format",     "--output-format",
            "--include-partial-messages",     "--replay-user-messages",               "--verbose",          "--mcp-config",
            "--strict-mcp-config",            "--permission-mode",                    "--setting-sources",  "--allowedTools",
            "--allowed-tools",                "--disallowedTools",                    "--disallowed-tools", "--permission-prompt-tool",
            "--append-system-prompt-file",    "--resume",                             "-r",                 "--continue",
            "-c",                             "--session-id",                         "--fork-session",     "--model",
            "--effort",                       "--settings",                           "--agents",           "--forward-subagent-text",
            "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--max-budget-usd",   "--worktree",
            "-w",
        },
        .codex => &.{
            "--json",                                     "--color",          "--skip-git-repo-check",           "--ignore-user-config",
            "--ignore-rules",                             "--sandbox",        "-s",                              "--cd",
            "-C",                                         "--model",          "-m",                              "--ask-for-approval",
            "-a",                                         "--approve-for-me", "--full-auto",                     "--yolo",
            "--dangerously-bypass-approvals-and-sandbox", "--listen",         "--dangerously-bypass-hook-trust",
        },
        .gemini => &.{ "--acp", "--experimental-acp", "--approval-mode", "--yolo", "-y", "--skip-trust", "--admin-policy", "--allowed-mcp-server-names", "--model", "-m", "--resume", "-r" },
        .antigravity => &.{ "--dangerously-skip-permissions", "--sandbox", "--model", "-m", "--continue", "-c", "--conversation", "--login" },
    };
}

/// The keys of Codex's `-c key=value` that are zigame's, by how they begin.
const our_codex_keys = [_][]const u8{ "approval_policy", "sandbox_mode", "sandbox_workspace_write", "mcp_servers.zigame", "hooks.", "model_auto_compact_token_limit" };

fn checkArguments(provider: Provider, arguments: []const []const u8) ?Problem {
    if (arguments.len > max_arguments) return .arguments_many;
    for (arguments, 0..) |argument, index| {
        if (argument.len == 0 or argument.len > max_path or std.mem.indexOfScalar(u8, argument, 0) != null) return .{ .argument_needs_dash = argument };
        if (std.mem.eql(u8, argument, "--")) return .argument_ends_options;
        // A bare word first would be taken for a message or a command.
        if (argument[0] != '-') {
            if (index == 0) return .{ .argument_needs_dash = argument };
            continue;
        }
        const option = argument[0 .. std.mem.indexOfScalar(u8, argument, '=') orelse argument.len];
        for (ourArguments(provider)) |ours| {
            // "-sread-only" is "-s read-only".
            const joined = ours.len == 2 and std.mem.startsWith(u8, argument, ours);
            if (joined or std.mem.eql(u8, option, ours)) return .{ .argument_ours = ours };
        }
        if (provider != .codex) continue;
        const key = codexKey(argument, if (index + 1 < arguments.len) arguments[index + 1] else "") orelse continue;
        for (our_codex_keys) |ours| if (std.mem.startsWith(u8, key, ours)) return .{ .argument_ours = ours };
    }
    return null;
}

/// The key of Codex's `-c key=value`, `-ckey=value`, `--config key=value` or
/// `--config=key=value`; null for another argument.
fn codexKey(argument: []const u8, next: []const u8) ?[]const u8 {
    const said = if (std.mem.eql(u8, argument, "-c") or std.mem.eql(u8, argument, "--config"))
        next
    else if (std.mem.startsWith(u8, argument, "--config="))
        argument["--config=".len..]
    else if (std.mem.startsWith(u8, argument, "-c") and argument.len > 2)
        std.mem.trimStart(u8, argument[2..], "=")
    else
        return null;
    return std.mem.trim(u8, said[0 .. std.mem.indexOfScalar(u8, said, '=') orelse said.len], " \"'");
}

/// **What the person typed, as arguments**: at spaces, but not inside "…" or '…'. A
/// backslash is a letter like any other, for Windows' paths. In `arena`; an open
/// quotation mark is `error.OpenQuote`.
pub fn splitArguments(arena: Allocator, text: []const u8) (Allocator.Error || error{OpenQuote})![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var quote: ?u8 = null;
    var begun = false;
    for (text) |byte| {
        if (quote) |open| {
            if (byte == open) quote = null else try current.append(arena, byte);
            continue;
        }
        switch (byte) {
            '"', '\'' => {
                quote = byte;
                begun = true;
            },
            ' ', '\t', '\r', '\n' => {
                if (begun) try out.append(arena, try current.toOwnedSlice(arena));
                begun = false;
            },
            else => {
                try current.append(arena, byte);
                begun = true;
            },
        }
    }
    if (quote != null) return error.OpenQuote;
    if (begun) try out.append(arena, try current.toOwnedSlice(arena));
    return out.toOwnedSlice(arena);
}

/// `splitArguments` backwards: a line that gives the same arguments again. In `arena`.
pub fn joinArguments(arena: Allocator, arguments: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (arguments, 0..) |argument, index| {
        if (index > 0) try out.append(arena, ' ');
        if (argument.len > 0 and std.mem.indexOfAny(u8, argument, " \t\r\n\"'") == null) {
            try out.appendSlice(arena, argument);
            continue;
        }
        // Each piece in the quotation mark that is not in it.
        var rest = argument;
        if (rest.len == 0) try out.appendSlice(arena, "\"\"");
        while (rest.len > 0) {
            const mark: u8 = if (rest[0] == '"') '\'' else '"';
            const end = std.mem.indexOfScalar(u8, rest, mark) orelse rest.len;
            try out.append(arena, mark);
            try out.appendSlice(arena, rest[0..end]);
            try out.append(arena, mark);
            rest = rest[end..];
        }
    }
    return out.toOwnedSlice(arena);
}

// ─── Paths ───────────────────────────────────────────────────────────────────

/// Whether `path` begins at the home folder: `~` alone, or before a slash.
pub fn isHomePath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '~') return false;
    return path.len == 1 or path[1] == '/' or (is_windows and path[1] == '\\');
}

/// `path` with its `~` filled in, in `arena`. Without a home folder it stays.
pub fn expand(arena: Allocator, path: []const u8, home: ?[]const u8) Allocator.Error![]const u8 {
    if (!isHomePath(path)) return arena.dupe(u8, path);
    const folder = home orelse return arena.dupe(u8, path);
    const below = std.mem.trimStart(u8, path[1..], "/\\");
    if (below.len == 0) return arena.dupe(u8, folder);
    return std.fs.path.join(arena, &.{ folder, below });
}

/// **What is wrong with the paths of `account` on this computer**: a program that is not
/// there, a folder that can't be read or that lies in a project. A folder that is not there
/// yet is made at the first start.
pub fn lookAtPaths(allocator: Allocator, io: std.Io, account: Account, home: ?[]const u8) Allocator.Error!?Problem {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (account.program.len > 0) {
        const path = try expand(arena, account.program, home);
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return switch (err) {
            error.AccessDenied, error.PermissionDenied => .program_not_runnable,
            else => .program_missing,
        };
        if (stat.kind == .directory) return .program_is_folder;
        if (!is_windows and stat.permissions.toMode() & 0o111 == 0) return .program_not_runnable;
    }
    if (account.folder.len > 0) {
        const path = try expand(arena, account.folder, home);
        if (try isInProject(arena, io, path, home)) return .folder_in_project;
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return switch (err) {
            error.FileNotFound => null,
            error.NotDir => .folder_is_file,
            else => .folder_closed,
        };
        if (stat.kind != .directory) return .folder_is_file;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return .folder_closed;
        defer dir.close(io);
        var entries = dir.iterate();
        _ = entries.next(io) catch return .folder_closed;
    }
    return null;
}

/// Whether `path` is a project's folder or below one. A checkpoint takes every file there
/// is, so the sign-in an agent keeps in its folder would go wherever the project goes. The
/// home folder is none, whatever lies in it.
fn isInProject(arena: Allocator, io: std.Io, path: []const u8, home: ?[]const u8) Allocator.Error!bool {
    var folder: ?[]const u8 = path;
    while (folder) |one| : (folder = std.fs.path.dirname(one)) {
        if (home) |own| if (std.mem.eql(u8, one, own)) return false;
        const manifest = try std.fs.path.join(arena, &.{ one, manifest_name });
        if (std.Io.Dir.cwd().access(io, manifest, .{})) |_| return true else |_| {}
    }
    return false;
}

test {
    _ = @import("account_tests.zig");
}
