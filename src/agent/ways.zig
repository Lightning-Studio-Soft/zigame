//! **Every way into a coding agent**, one table: the setup card, Settings, `/login`,
//! `zigame agent-setup` and the answers about agents all read it. What a program is told
//! here was asked of the program itself (its `--help`, its sign-in up to the maker's page):
//! Claude Code 2.1.357, Codex 0.180.0 and Antigravity CLI 1.6.3, on Linux on 2026-12-23; on
//! macOS only the sign-in up to that page. Whether an account comes out at the other end was
//! seen by nobody here.
//!
//! - zigame shows and opens a maker's own page and no other (`isMakersLink`).
//! - A key goes to the maker's program through its input, never on a command line, and
//!   zigame keeps none of it. Where the program reads one from a variable alone, it is a
//!   secret variable of an account (`accounts.zig`).
//! - A way is offered when the program that is there says it takes it (`isTaken`).
const std = @import("std");
const builtin = @import("builtin");
const account_mod = @import("account.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");

const Account = account_mod.Account;
const Allocator = std.mem.Allocator;
const Provider = api.Provider;
const Variable = account_mod.Variable;

const is_windows = builtin.os.tag == .windows;

/// One way in.
pub const Way = struct {
    /// What `zigame agent-setup --way` takes.
    id: []const u8,
    /// Its button.
    name: []const u8,
    /// Who it is for, or what happens, in a line.
    about: []const u8,
    how: How,
    /// What its program's help must name for it to be offered; "" always.
    needs: []const u8 = "",
};

pub const How = union(enum) {
    /// The maker's page in the browser. A code may be asked for on the program's input.
    browser: []const []const u8,
    /// A page on any device, where the code the program prints is typed in.
    device: []const []const u8,
    /// The program reads a key from its input and keeps it itself.
    key: Key,
    /// The program reads it from its environment: an account's form, filled in this far.
    account: Form,
    /// The program does it in its own window alone.
    outside,

    pub const Key = struct { args: []const []const u8, label: []const u8 };
    pub const Form = struct {
        variables: []const Variable = &.{},
        arguments: []const []const u8 = &.{},
        /// What the person has to do besides, in words; "" for nothing.
        besides: []const u8 = "",
    };
};

const claude_ways = [_]Way{
    .{ .id = "plan", .name = "Claude plan", .about = "Pro, Max, Team or Enterprise. Your browser opens and asks which account.", .how = .{ .browser = &.{ "auth", "login", "--claudeai" } }, .needs = "--claudeai" },
    .{ .id = "console", .name = "Pay by use", .about = "Anthropic Console, for an account that pays for what it uses. Your browser opens.", .how = .{ .browser = &.{ "auth", "login", "--console" } }, .needs = "--console" },
    .{ .id = "sso", .name = "Company sign-in", .about = "Single sign-on, where your company set it up for Claude. Your browser opens.", .how = .{ .browser = &.{ "auth", "login", "--sso" } }, .needs = "--sso" },
    // Outside: https://code.claude.com/docs/en/env-vars, checked 2026-12-23
    .{ .id = "key", .name = "API key", .about = "A key from Anthropic Console. It becomes an account of its own, beside your plan.", .how = .{ .account = .{
        .variables = &.{.{ .name = "ANTHROPIC_API_KEY", .secret = true }},
    } } },
    .{ .id = "gateway", .name = "Gateway or router", .about = "Your company's gateway, or a service that passes Claude on: its address and its token.", .how = .{ .account = .{
        .variables = &.{ .{ .name = "ANTHROPIC_BASE_URL", .value = "https://" }, .{ .name = "ANTHROPIC_AUTH_TOKEN", .secret = true } },
    } } },
    .{ .id = "bedrock", .name = "Amazon Bedrock", .about = "Claude from your AWS account, with the AWS sign-in this computer has.", .how = .{ .account = .{
        .variables = &.{ .{ .name = "CLAUDE_CODE_USE_BEDROCK", .value = "1" }, .{ .name = "AWS_REGION", .value = "us-east-1" } },
        .besides = "Sign in to AWS on this computer first (aws login), or add AWS_BEARER_TOKEN_BEDROCK as a secret with a Bedrock key.",
    } } },
    .{ .id = "vertex", .name = "Google Cloud", .about = "Claude from your Google Cloud project, with the sign-in this computer has.", .how = .{ .account = .{
        .variables = &.{ .{ .name = "CLAUDE_CODE_USE_VERTEX", .value = "1" }, .{ .name = "CLOUD_ML_REGION", .value = "global" }, .{ .name = "ANTHROPIC_VERTEX_PROJECT_ID", .value = "" } },
        .besides = "Sign in to Google Cloud on this computer first: gcloud auth application-default login.",
    } } },
};

const codex_ways = [_]Way{
    .{ .id = "plan", .name = "ChatGPT account", .about = "Your ChatGPT plan. Your browser opens and asks which account.", .how = .{ .browser = &.{"login"} } },
    .{ .id = "device", .name = "Code on another device", .about = "For a computer whose browser can't be used: a page to open anywhere and a code to type there.", .how = .{ .device = &.{ "login", "--device-auth" } }, .needs = "--device-auth" },
    .{ .id = "key", .name = "API key", .about = "A key from OpenAI's platform, which pays by use.", .how = .{ .key = .{ .args = &.{ "login", "--with-api-key" }, .label = "OpenAI API key" } }, .needs = "--with-api-key" },
    .{ .id = "token", .name = "Access token", .about = "One that your company's ChatGPT workspace gave you for Codex.", .how = .{ .key = .{ .args = &.{ "login", "--with-access-token" }, .label = "Codex access token" } }, .needs = "--with-access-token" },
    // Outside: https://learn.chatgpt.com/docs/enterprise/connect-to-a-gateway, checked 2026-12-23
    .{ .id = "gateway", .name = "Gateway or router", .about = "Your company's gateway, or a service that passes models on: its address and its key.", .how = .{ .account = .{
        .arguments = &.{ "-c", "model_provider=gateway", "-c", "model_providers.gateway.name=Gateway", "-c", "model_providers.gateway.base_url=" ++ account_mod.example_address, "-c", "model_providers.gateway.wire_api=responses", "-c", "model_providers.gateway.env_key=GATEWAY_KEY" },
        .variables = &.{.{ .name = "GATEWAY_KEY", .secret = true }},
        .besides = "In the launch arguments, put your gateway's address in place of " ++ account_mod.example_address ++ ".",
    } } },
    // Outside: https://learn.chatgpt.com/docs/amazon-bedrock, checked 2026-12-23
    .{ .id = "bedrock", .name = "Amazon Bedrock", .about = "OpenAI's models from your AWS account, with the AWS sign-in this computer has.", .how = .{ .account = .{
        .arguments = &.{ "-c", "model_provider=amazon-bedrock-runtime", "-c", "web_search=disabled" },
        .variables = &.{.{ .name = "AWS_REGION", .value = "us-east-2" }},
        .besides = "Sign in to AWS on this computer first (aws login), or add AWS_BEARER_TOKEN_BEDROCK as a secret with a Bedrock key.",
    } } },
};

const gemini_ways = [_]Way{
    // Outside: https://geminicli.com/docs/get-started/authentication, checked 2026-12-22
    .{ .id = "terminal", .name = "In a terminal", .about = "Gemini CLI signs in outside the editor: run gemini once in a terminal, and it asks how.", .how = .outside },
    .{ .id = "key", .name = "API key", .about = "A Gemini API key from Google AI Studio. It becomes an account of its own.", .how = .{ .account = .{
        .variables = &.{.{ .name = "GEMINI_API_KEY", .secret = true }},
    } } },
};

/// The longest `deviceCode`.
pub const max_code_len = 16;

const antigravity_ways = [_]Way{
    .{ .id = "plan", .name = "Google account", .about = "Your own, or your company's with its Google Cloud or Gemini license. Your browser opens.", .how = .{ .browser = &.{"login"} } },
    .{ .id = "link", .name = "Browser on another device", .about = "For a computer whose browser can't be used: a page to open anywhere, which gives you a code.", .how = .{ .browser = &.{ "login", "--no-browser" } }, .needs = "--no-browser" },
    // Outside: https://antigravity.google/docs/install, checked 2026-12-23
    .{ .id = "key", .name = "Gemini API key", .about = "A key that pays by use. Antigravity CLI wants one line in its own settings for it.", .how = .{ .account = .{
        .variables = &.{.{ .name = "GEMINI_API_KEY", .secret = true }},
        .besides = "Add \"modelProvider\": \"gemini\" to the file .gemini/antigravity-cli/settings.json in your home folder. zigame leaves that file to you.",
    } } },
    // Outside: https://antigravity.google/docs/business/authentication, checked 2026-12-23
    .{ .id = "cloud", .name = "Google Cloud", .about = "Your company's project, with the Google Cloud sign-in this computer has.", .how = .{ .account = .{
        .variables = &.{ .{ .name = "AGY_ADC_AUTH", .value = "true" }, .{ .name = "GOOGLE_CLOUD_LOCATION", .value = "global" } },
        .besides = "Sign in to Google Cloud on this computer first: gcloud auth application-default login.",
    } } },
};

/// **The ways into `provider`**, the one most people want first.
pub fn of(provider: Provider) []const Way {
    return switch (provider) {
        .claude => &claude_ways,
        .codex => &codex_ways,
        .gemini => &gemini_ways,
        .antigravity => &antigravity_ways,
    };
}

/// The way of that id; null for none.
pub fn find(provider: Provider, id: []const u8) ?*const Way {
    for (of(provider)) |*way| if (std.mem.eql(u8, way.id, id)) return way;
    return null;
}

/// **The program's own sign-in, nothing said about how**: what the main button runs. It
/// goes the way the maker, or a rule of the person's company, sets. Null for a program that
/// signs in in its own window alone.
pub fn plainSignIn(provider: Provider) ?[]const []const u8 {
    return switch (provider) {
        .claude => &.{ "auth", "login" },
        .codex, .antigravity => &.{"login"},
        .gemini => null,
    };
}

/// The arguments that sign out; null where the program has no such command.
pub fn signOut(provider: Provider) ?[]const []const u8 {
    return switch (provider) {
        .claude => &.{ "auth", "logout" },
        .codex, .antigravity => &.{"logout"},
        .gemini => null,
    };
}

/// Why an account may still be signed in after its program signed out.
pub fn stillSignedIn(set_up: ?*const launch.SetUp) []const u8 {
    if (set_up) |one| if (one.account.variables.len > 0) return "One of its variables may bring its sign-in: take that out of the account.";
    return "A key in this computer's own variables, or a rule of your company's, may bring its sign-in.";
}

/// What a person does to sign out of a program that has no command for it.
pub const gemini_sign_out = "Gemini CLI signs out in its own window: run gemini in a terminal and type /auth.";

// ─── What the program that is there takes ────────────────────────────────────

/// The arguments that print what the sign-in takes; null for a program without one.
pub fn helpArgs(provider: Provider) ?[]const []const u8 {
    return switch (provider) {
        .claude => &.{ "auth", "login", "--help" },
        .codex, .antigravity => &.{ "login", "--help" },
        .gemini => null,
    };
}

/// Whether the program whose `help` this is takes `way`. Without its help nobody knows, and
/// only what every version takes is offered.
pub fn isTaken(way: *const Way, help: []const u8) bool {
    return way.needs.len == 0 or std.mem.indexOf(u8, help, way.needs) != null;
}

/// **Ask the program at `executable` what its sign-in takes.** Blocks for a moment: never
/// on a frame. "" when it does not say. The caller's to free.
pub fn askHelp(allocator: Allocator, io: std.Io, provider: Provider, executable: []const u8, set_up: ?*const launch.SetUp) Allocator.Error![]u8 {
    const args = helpArgs(provider) orelse return allocator.dupe(u8, "");
    var argv: [4][]const u8 = undefined;
    argv[0] = executable;
    @memcpy(argv[1..][0..args.len], args);
    var environ = try launch.environ(allocator, null, set_up);
    defer environ.deinit();
    const result = launch.run(allocator, io, &environ, .{
        .argv = argv[0 .. args.len + 1],
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(32 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
        .create_no_window = true,
    }) catch return allocator.dupe(u8, "");
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);
    // Some print it where errors go.
    return allocator.dupe(u8, if (result.stdout.len > 0) result.stdout else result.stderr);
}

// ─── The maker's page ────────────────────────────────────────────────────────

/// The hosts of `provider`'s maker that a sign-in may lead to, each with what is under it.
fn hosts(provider: Provider) []const []const u8 {
    return switch (provider) {
        .claude => &.{ "claude.ai", "claude.com", "anthropic.com" },
        .codex => &.{ "openai.com", "chatgpt.com" },
        .gemini, .antigravity => &.{ "accounts.google.com", "antigravity.google" },
    };
}

/// **Whether `link` is a page of `provider`'s own maker.** A program may print any address,
/// and one that is not itself may print a likeness: zigame opens and shows no other.
pub fn isMakersLink(provider: Provider, link: []const u8) bool {
    const start = "https://";
    if (!std.mem.startsWith(u8, link, start)) return false;
    const rest = link[start.len..];
    const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    // Letters, digits, dots and dashes: no "name@", no port, nothing to be read two ways.
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return false;
    for (link) |byte| if (byte <= ' ' or byte >= 0x7f) return false;
    for (hosts(provider)) |own| {
        if (std.ascii.eqlIgnoreCase(host, own)) return true;
        if (host.len > own.len and host[host.len - own.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, own)) return true;
    }
    return false;
}

/// The code to type on the page, when `line` is one ("ABCD-EFGHI"); null for another line.
pub fn deviceCode(line: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, line, " \t\r\n");
    if (text.len < 7 or text.len > max_code_len) return null;
    var dashes: usize = 0;
    for (text) |byte| {
        if (byte == '-') dashes += 1 else if (!std.ascii.isUpper(byte) and !std.ascii.isDigit(byte)) return null;
    }
    return if (dashes == 1 and text[0] != '-' and text[text.len - 1] != '-') text else null;
}

// ─── When it does not work ───────────────────────────────────────────────────

/// **Why a sign-in ended without an account**, when its program said so in words that are
/// known; null leaves it to the general sentence. Only a maker's own words are looked at.
pub fn whyNot(provider: Provider, said: []const u8) ?[]const u8 {
    const Known = struct { of: ?Provider = null, words: []const u8, sentence: []const u8 };
    const known = [_]Known{
        .{ .of = .codex, .words = "device code login is not enabled", .sentence = device_off },
        .{ .of = .codex, .words = "device code request failed with status 403", .sentence = device_off },
        .{ .of = .codex, .words = "device code request failed with status 404", .sentence = device_off },
        .{ .of = .codex, .words = "address already in use", .sentence = "Another sign-in of Codex is still waiting on this computer. End that one, then try again." },
        .{ .of = .codex, .words = "no api key provided", .sentence = "No key arrived. Paste it, then press the button once more." },
        .{ .of = .claude, .words = "code wasn't accepted", .sentence = "That code was not taken: it may be incomplete, too old or used already. Start again for a new one." },
        .{ .words = "getaddrinfo", .sentence = no_network },
        .{ .words = "enotfound", .sentence = no_network },
        .{ .words = "could not resolve host", .sentence = no_network },
        .{ .words = "dns error", .sentence = no_network },
        .{ .words = "no such host", .sentence = no_network },
    };
    for (known) |one| {
        if (one.of) |its| if (its != provider) continue;
        if (std.ascii.findIgnoreCase(said, one.words) != null) return one.sentence;
    }
    return null;
}

const device_off = "Signing in with a code is turned off for your ChatGPT account. Turn on device code login in ChatGPT's security settings (in a company, its administrator does), then try again.";
const no_network = "The sign-in could not reach its maker. Check that this computer is online, then try again.";

// ─── The same in a terminal ──────────────────────────────────────────────────

/// **What a person types to do it themselves**, for exactly this set-up: its folder, its
/// variables, its program. A secret is left out, and never shown. `args` null runs the
/// program alone. In `arena`.
pub fn terminalCommand(arena: Allocator, provider: Provider, set_up: ?*const launch.SetUp, args: ?[]const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const account: Account = if (set_up) |one| one.account else .{ .agent = provider };
    if (account.folder.len > 0) if (account_mod.folderVariable(provider)) |name| try putVariable(arena, &out, name, account.folder);
    for (account.variables) |variable| if (!variable.secret) try putVariable(arena, &out, variable.name, variable.value);
    if (account.program.len > 0) {
        // PowerShell runs a path in quotation marks only when it is told to.
        if (is_windows and needsQuotes(account.program)) try out.appendSlice(arena, "& ");
        try putWord(arena, &out, account.program);
    } else try out.appendSlice(arena, programName(provider));
    for (args orelse &.{}) |arg| {
        try out.append(arena, ' ');
        try putWord(arena, &out, arg);
    }
    return out.toOwnedSlice(arena);
}

/// What `provider`'s program is called in a terminal.
pub fn programName(provider: Provider) []const u8 {
    return switch (provider) {
        .claude => "claude",
        .codex => "codex",
        .gemini => "gemini",
        .antigravity => "agy",
    };
}

fn putVariable(arena: Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) Allocator.Error!void {
    if (is_windows) {
        try out.print(arena, "$env:{s}=", .{name});
        try putQuoted(arena, out, value);
        return out.appendSlice(arena, "; ");
    }
    try out.print(arena, "{s}=", .{name});
    try putWord(arena, out, value);
    try out.append(arena, ' ');
}

fn needsQuotes(word: []const u8) bool {
    if (word.len == 0) return true;
    for (word) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_./:=+,@" ++ (if (is_windows) "\\" else ""), byte) == null) return true;
    return false;
}

fn putWord(arena: Allocator, out: *std.ArrayList(u8), word: []const u8) Allocator.Error!void {
    if (needsQuotes(word)) return putQuoted(arena, out, word);
    try out.appendSlice(arena, word);
}

/// In single quotation marks, where neither shell reads anything but the mark itself.
fn putQuoted(arena: Allocator, out: *std.ArrayList(u8), word: []const u8) Allocator.Error!void {
    try out.append(arena, '\'');
    for (word) |byte| {
        if (byte == '\'') try out.appendSlice(arena, if (is_windows) "''" else "'\\''") else try out.append(arena, byte);
    }
    try out.append(arena, '\'');
}

test {
    _ = @import("ways_tests.zig");
    _ = @import("gateway_tests.zig");
    _ = @import("secret_places_tests.zig");
}
