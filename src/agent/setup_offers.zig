//! **What each maker offers**, for somebody who has no coding agent yet: which
//! account goes with which agent, whether a free one does, what the cheapest plan
//! costs, how old one has to be, and how large the download is.
//!
//! One table, and the only place for any of it: the setup card, `zigame
//! agent-setup`, `zigame doctor` and the answers about agents read it here. Every
//! row says the day its facts were looked up and the page they stand on. Prices
//! are the maker's to change, so what a person reads says "about" and the day, and
//! never how much work a plan is good for.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const maker_install = @import("maker_install.zig");

/// What a coding agent is, once, for somebody who never heard of one.
pub const what_is_an_agent = "A coding agent is the AI that builds what you ask for in this chat. It is a program of another company, on an account you have there.";

/// The one question of the card.
pub const question = "Which of these do you already pay for, or have an account with?";

/// What a person may answer to `question`.
pub const Account = enum {
    claude,
    chatgpt,
    google,
    none,

    /// The word on its button.
    pub fn label(self: Account) []const u8 {
        return switch (self) {
            .claude => "Claude",
            .chatgpt => "ChatGPT",
            .google => "Google",
            .none => "None of these",
        };
    }

    /// The agent it leads to. "None" gets the one a free account can do today
    /// with the fewest conditions (`for_none`).
    pub fn provider(self: Account) api.Provider {
        return switch (self) {
            .claude => .claude,
            .chatgpt => .codex,
            .google => .antigravity,
            .none => for_none,
        };
    }
};

/// The agent for somebody with no account at all: it has to have `Offer.free`.
/// Codex and Antigravity CLI both do. Codex goes first: it may be used from 13
/// years on (Antigravity CLI from 18), and whole turns of it have run in zigame
/// on a real account.
pub const for_none: api.Provider = .codex;

/// One number a system.
pub const PerSystem = struct {
    windows: u32,
    macos: u32,
    linux: u32,

    /// This system's.
    pub fn here(self: PerSystem) u32 {
        return switch (builtin.os.tag) {
            .windows => self.windows,
            .macos => self.macos,
            else => self.linux,
        };
    }
};

/// One maker's offer.
pub const Offer = struct {
    provider: api.Provider,
    /// The program as a person reads it.
    name: []const u8,
    /// Whose it is.
    maker: []const u8,
    /// The account it works on, as its owner calls it.
    account: []const u8,
    /// A free account is enough.
    free: bool,
    /// What it costs, as a sentence. A plan's limits are its maker's to say.
    price: []const u8,
    /// Least age its maker asks for (13 with a parent's yes); null where its
    /// pages name none.
    least_age: ?u8,
    /// Where the price stands.
    page: []const u8,
    /// The day the row was looked up.
    checked: []const u8,
    /// What is loaded, in megabytes: near enough to say "about".
    download_mb: PerSystem,
    /// What has to be free while it installs: the download, what is unpacked from
    /// it and the copy that stays.
    needs_free_mb: PerSystem,
    /// Runs the maker's own installer (`maker_install.zig`); a CLI that only comes
    /// with npm has none.
    installs_here: bool = true,

    /// Why this one, for somebody who gave `account` as their answer.
    pub fn why(self: Offer, account: Account) []const u8 {
        return switch (account) {
            .claude => "It works on the Claude account you have.",
            .chatgpt => "It works on the ChatGPT account you have.",
            .google => "It works on the Google account you have.",
            .none => if (self.free) "Its maker lets a free account use it, and you can make one on the way." else "",
        };
    }
};

/// Every offer, in the order the card lists them.
pub const all = [_]Offer{
    .{
        .provider = .claude,
        .name = "Claude Code",
        .maker = "Anthropic",
        .account = "Claude",
        .free = false,
        // Outside: https://claude.com/pricing and https://code.claude.com/docs/en/setup, checked 2026-12-31
        .price = "It needs a paid Claude plan (Pro is $20 a month) or an Anthropic API key, paid by use. The free Claude account does not include it.",
        .least_age = 18,
        .page = "https://claude.com/pricing",
        .checked = "2026-12-31",
        // Outside: https://downloads.claude.ai/claude-code-releases/2.1.357/manifest.json, checked 2026-12-23
        .download_mb = .{ .windows = 330, .macos = 340, .linux = 330 },
        // The program three times over for a moment, on every system (`setup_offers_tests.zig` has what was measured).
        .needs_free_mb = .{ .windows = 1100, .macos = 1100, .linux = 1100 },
    },
    .{
        .provider = .codex,
        .name = "Codex",
        .maker = "OpenAI",
        .account = "ChatGPT",
        .free = true,
        // Outside: https://help.openai.com/en/articles/11369540, https://chatgpt.com/pricing, checked 2026-12-31
        .price = "OpenAI: \"Codex is included across ChatGPT plans, including Free and Go.\" Go is $8 a month, Plus $20. An OpenAI API key, paid by use, works too.",
        .least_age = 13,
        .page = "https://chatgpt.com/pricing",
        .checked = "2026-12-31",
        // Outside: https://github.com/openai/codex/releases/tag/rust-v0.180.0 (codex-package-*.tar.gz), checked 2026-12-23
        .download_mb = .{ .windows = 210, .macos = 180, .linux = 200 },
        .needs_free_mb = .{ .windows = 900, .macos = 800, .linux = 900 },
    },
    .{
        .provider = .antigravity,
        .name = "Antigravity CLI",
        .maker = "Google",
        .account = "Google",
        .free = true,
        // Outside: https://antigravity.google/pricing and https://antigravity.google/docs/plans, checked 2026-12-31
        .price = "Google: the free plan is \"$0/month\" and has Antigravity CLI in it, with a basic quota that is refilled every week. Google AI Pro is $19.99 a month.",
        // Outside: https://antigravity.google/docs/faq, checked 2026-12-31
        .least_age = 18,
        .page = "https://antigravity.google/pricing",
        .checked = "2026-12-31",
        // Outside: https://antigravity.google/cli/install.sh, its manifests, checked 2026-12-23
        .download_mb = .{ .windows = 335, .macos = 120, .linux = 135 },
        // On Linux and a Mac it comes packed, and is unpacked beside the archive.
        .needs_free_mb = .{ .windows = 800, .macos = 1000, .linux = 1000 },
    },
    .{
        .provider = .gemini,
        .name = "Gemini CLI",
        .maker = "Google",
        .account = "Gemini API",
        .free = false,
        // Outside: https://developers.google.com/gemini-code-assist/resources/faqs, checked 2026-12-22
        .price = "It needs a paid Gemini API key, or your company's Gemini Code Assist licence. Google closed it to personal accounts in June 2026.",
        .least_age = null,
        .page = "https://geminicli.com/docs/get-started/authentication",
        .checked = "2026-12-22",
        .download_mb = .{ .windows = 0, .macos = 0, .linux = 0 },
        .needs_free_mb = .{ .windows = 0, .macos = 0, .linux = 0 },
        .installs_here = false,
    },
};

/// The offer for `provider`.
pub fn of(provider: api.Provider) *const Offer {
    for (&all) |*offer| {
        if (offer.provider == provider) return offer;
    }
    unreachable; // the comptime check below: every provider has a row
}

comptime {
    for (std.enums.values(api.Provider)) |provider| {
        var rows: usize = 0;
        for (all) |offer| rows += @intFromBool(offer.provider == provider);
        if (rows != 1) @compileError("setup_offers.all needs one row for " ++ @tagName(provider));
    }
}

/// **What Install does**, before anybody presses it: whose installer, from which
/// address, how large, what it changes, and that it needs no administrator.
pub fn whatIsRun(buffer: []u8, provider: api.Provider) []const u8 {
    const offer = of(provider);
    const one = maker_install.recipe(provider) orelse
        return "Install runs npm, a part of Node.js, which has to be on this computer first: " ++ maker_install.npm_command;
    return std.fmt.bufPrint(buffer, "Install loads about {d} MB from {s} with {s}'s own installer ({s}) and puts it into your home folder.{s} No administrator is needed.", .{ offer.download_mb.here(), one.host, offer.maker, one.script, if (one.joins_path) " It also adds itself to your PATH, so a terminal finds it." else "" }) catch "";
}

/// "Looked up on 23 December 2026", from a row's `checked`.
pub fn checkedWords(buffer: []u8, offer: *const Offer) []const u8 {
    const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
    const day = std.fmt.parseInt(u8, offer.checked[8..10], 10) catch return "";
    const month = std.fmt.parseInt(u8, offer.checked[5..7], 10) catch return "";
    if (month < 1 or month > months.len) return "";
    return std.fmt.bufPrint(buffer, "Looked up on {d} {s} {s}.", .{ day, months[month - 1], offer.checked[0..4] }) catch "";
}

/// The least age, as a sentence.
pub fn ageWords(buffer: []u8, offer: *const Offer) []const u8 {
    const age = offer.least_age orelse return "";
    if (age < 18) return std.fmt.bufPrint(buffer, "For people of {d} and older; under 18 with a parent's permission.", .{age}) catch "";
    return std.fmt.bufPrint(buffer, "For people of {d} and older.", .{age}) catch "";
}

test {
    _ = @import("setup_offers_tests.zig");
}
