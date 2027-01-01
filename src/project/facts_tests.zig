//! The answers about zigame are whole, and as true as a test can hold them: the
//! agents it starts, the systems it builds for and the files it takes are named,
//! the addresses are the repository's, and what they point at is there.
const std = @import("std");
const facts = @import("facts.zig");
const features = @import("features.zig");
const publish_settings = @import("publish_settings.zig");
const asked = @import("../knowhow/asked.zig");
const agent_api = @import("../agent/api.zig");
const import = @import("../assets/import.zig");
const net = @import("../net/net.zig");
const packages = @import("../packages/packages.zig");
const runtimes = @import("../package/runtimes.zig");
const doc_sections = @import("doc_sections.zig");

const testing = std.testing;

/// Every line of what is wrong, printed at once.
const Problems = struct {
    text: std.Io.Writer.Allocating,

    fn init() Problems {
        return .{ .text = .init(testing.allocator) };
    }

    fn deinit(self: *Problems) void {
        self.text.deinit();
    }

    fn add(self: *Problems, comptime format: []const u8, args: anytype) !void {
        try self.text.writer.print(format ++ "\n", args);
    }

    fn none(self: *Problems) !void {
        if (self.text.written().len == 0) return;
        std.debug.print("\n{s}", .{self.text.written()});
        return error.FactsNotWhole;
    }
};

fn answerOf(key: []const u8) []const u8 {
    return (facts.find(key) orelse @panic("no such fact")).answer;
}

fn has(text: []const u8, words: []const u8) bool {
    return std.ascii.findIgnoreCase(text, words) != null;
}

test "facts: every answer is short, whole and asked for" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (facts.all, 0..) |*fact, index| {
        for (facts.all[0..index]) |*other| {
            if (std.mem.eql(u8, other.key, fact.key)) try problems.add("two facts are called {s}", .{fact.key});
        }
        if (features.find(fact.key) != null) try problems.add("{s} is a fact and a feature: a question has to name one", .{fact.key});
        if (fact.name.len > 52) try problems.add("{s}: a heading of {d} letters; 52 is the most", .{ fact.key, fact.name.len });
        if (fact.answer.len > facts.most_letters) try problems.add("{s}: {d} letters; an answer is read in one go, {d} is the most", .{ fact.key, fact.answer.len, facts.most_letters });
        if (fact.answer[fact.answer.len - 1] != '.') try problems.add("{s}: whole sentences, with a full stop", .{fact.key});
        if (has(fact.answer, "  ") or has(fact.answer, "—")) try problems.add("{s}: two spaces, or a dash", .{fact.key});
        if (fact.doc) |section| {
            const bytes = doc_sections.find(section.file) orelse {
                try problems.add("{s}: no document docs/{s}", .{ fact.key, section.file });
                continue;
            };
            if (!doc_sections.hasHeading(bytes, section.heading)) try problems.add("{s}: docs/{s} has no section \"{s}\"", .{ fact.key, section.file, section.heading });
        }
        const found = for (&asked.all) |*question| {
            const named = for (question.rows) |row| {
                if (std.mem.eql(u8, row, fact.key)) break true;
            } else false;
            if (named) break true;
        } else false;
        if (!found) try problems.add("{s}: no question in src/knowhow/asked.zig finds it", .{fact.key});
    }
    // And no question asks for a row that is not there.
    for (&asked.all) |*question| {
        for (question.rows) |row| {
            if (std.mem.eql(u8, row, asked.overview)) continue;
            if (features.find(row) == null and facts.find(row) == null) try problems.add("\"{s}\" wants the row {s}, which is not there", .{ question.asks, row });
        }
    }
    try problems.none();
}

test "facts: the agents, the systems and the files named are the ones there are" {
    for (std.enums.values(agent_api.Provider)) |provider| {
        try testing.expect(has(answerOf("agents"), @tagName(provider)));
        try testing.expect(has(features.find("agent").?.what, @tagName(provider)));
    }
    for (publish_settings.all_targets) |target| {
        const name = switch (target) {
            .windows, .linux, .macos => target.label(),
            .web => "browser",
            .installer => continue, // a way to pack the Windows one
        };
        if (target != .web) try testing.expect(has(answerOf("systems"), if (target == .macos) "Macs" else name));
        try testing.expect(has(answerOf("consoles"), name));
    }
    var extensions = std.mem.tokenizeAny(u8, import.extensions_text, " .");
    while (extensions.next()) |extension| {
        const word = if (std.mem.eql(u8, extension, "jpg"))
            "JPEG"
        else if (std.mem.eql(u8, extension, "ttf") or std.mem.eql(u8, extension, "otf"))
            "fonts"
        else
            extension;
        if (!has(features.find("import").?.what, word)) {
            std.debug.print("\nthe row `import` does not say that {s} files come in\n", .{extension});
            return error.FileTypeNotNamed;
        }
    }
}

test "facts: what an agent costs to try is said as its maker has it, and nobody is sent to an account that is closed" {
    // Codex and Antigravity CLI work on a free account, Claude Code on none that is
    // free, and Google closed Gemini CLI to personal accounts in June 2026.
    var problems: Problems = .init();
    defer problems.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "cost", "free ChatGPT account" },
        .{ "agents", "free one too" },
        .{ "agents", "paid Claude plan" },
        .{ "agents", "paid API key" },
        .{ "gemini", "paid Gemini API key" },
        .{ "gemini", "closed it to personal accounts" },
        .{ "gemini", "Antigravity CLI (agy) takes a personal Google account" },
        .{ "gemini", "Enable Telemetry" },
    }) |said| {
        if (!has(if (facts.find(said[0])) |fact| fact.answer else "", said[1])) try problems.add("{s} does not say \"{s}\"", said);
    }
    for (facts.all) |*fact| {
        if (has(fact.answer, "Google account") and !has(fact.answer, "Antigravity CLI")) try problems.add("{s} sends somebody to a Google account, and not to the agent that takes one", .{fact.key});
    }
    if (!has(features.Need.says(.agent), "free ChatGPT account")) try problems.add("the need of an agent does not say that one can be had for nothing", .{});
    try problems.none();
}

test "facts: the addresses are the repository's, and what is new is in the list" {
    for ([_][]const u8{ facts.issues_url, facts.discussions_url, facts.changelog_url }) |url| {
        try testing.expect(std.mem.startsWith(u8, url, runtimes.release_repository ++ "/"));
    }
    // Every feature of the newest version is named, or counted once there is no more room.
    var named: usize = 0;
    var more: usize = 0;
    for (features.all) |*feature| {
        if (!std.mem.eql(u8, feature.since, facts.newest)) continue;
        if (has(answerOf("news"), feature.name)) named += 1 else more += 1;
    }
    try testing.expect(named >= 4);
    var buffer: [32]u8 = undefined;
    if (more > 0) try testing.expect(has(answerOf("news"), try std.fmt.bufPrint(&buffer, "; and {d} more. ", .{more})));
}

test "facts: what zigame cannot do is said first" {
    for ([_][]const u8{ "phones", "consoles", "vr", "together", "other_engines" }) |key| {
        const answer = answerOf(key);
        const first = answer[0 .. std.mem.indexOfAny(u8, answer, ".:") orelse answer.len];
        const says_no = std.mem.startsWith(u8, first, "No") or has(first, " not ");
        if (!says_no) {
            std.debug.print("\n{s} begins \"{s}\": the no comes first, then what is possible\n", .{ key, first });
            return error.NoIsHidden;
        }
    }
}

test "facts and features: no text says what is planned" {
    // What zigame lacks is said as it is today. What comes, and when, is announced
    // by the people who make it, never by a list that nobody reads again.
    const promises = [_][]const u8{ "is planned", "are planned", "planned for", "coming soon", "soon.", "upcoming", "roadmap", "without a date" };
    var problems: Problems = .init();
    defer problems.deinit();
    for (promises) |words| {
        for (facts.all) |*fact| if (has(fact.answer, words)) try problems.add("{s} promises something: \"{s}\"", .{ fact.key, words });
        for (features.all) |*feature| {
            if (has(feature.what, words) or has(feature.how, words)) try problems.add("{s} promises something: \"{s}\"", .{ feature.key, words });
        }
    }
    try problems.none();
}

/// What a text has to say of itself, and what one said that was not so. Somebody
/// relies on each: they pay for a certificate that ends no warning, or trust an
/// Undo on a computer without git.
const Told = struct {
    key: []const u8,
    says: []const []const u8,
    never: []const []const u8 = &.{},
};

const as_it_is = [_]Told{
    .{ .key = "signing", .says = &.{ "goes once enough people have run the game", "Windows games are signed on Windows, Mac games on a Mac", "Smart App Control" }, .never = &.{ "see no warning", "signs every build" } },
    .{ .key = "publish", .says = &.{ "downloads a part once", "gets its icon when it is built on Windows" } },
    .{ .key = "web", .says = &.{ "Chrome, Edge, Safari 26 and Firefox", "on Linux it depends on the graphics card", "downloads a part once" } },
    .{ .key = "internet", .says = &.{"the first build for another system, or for the web, fetches a part once"} },
    .{ .key = "itch", .says = &.{"On Linux and a Mac, do that once in a terminal instead, and the sheet notices: zigame publish <project> connect"} },
    .{ .key = "game_updates", .says = &.{ "--update https://", "on each system you ship for" } },
    .{ .key = "size", .says = &.{ "about 3 MB in a browser, 22 to 25 MB on Windows and Linux, zipped", "names the three largest files" } },
    .{ .key = "what_agent", .says = &.{ "zigame has no AI of its own", "The editor works without an agent, too" } },
    .{ .key = "stores", .says = &.{ "Steam asks 100 US dollars once for each game", "achievements, friends, cloud saves, ads and purchases inside a game are not in zigame" } },
    .{ .key = "kits", .says = &.{"What these three give away is free in a game you sell, too"} },
    .{ .key = "online", .says = &.{ players_said, "no server needed", "the host's router has to let the others in", "<address>:<port>", "No accounts, lobbies, matchmaking, leaderboards or chat" } },
    .{ .key = "films", .says = &.{"The editor has no sheet to move a shot by hand"} },
    .{ .key = "translate", .says = &.{ "in the language of the player's computer", "The editor and /help are in English" } },
    .{ .key = "upgrade", .says = &.{ "both versions play it when both are on this computer", "on the card that asks", "zigame upgrade <project>" } },
    .{ .key = "scripts", .says = &.{"can move to Zig, once its compiler is on this computer"} },
    .{ .key = "languages", .says = &.{"can be in Zig, once its compiler is on this computer"} },
    .{ .key = "vehicles", .says = &.{"a boat's engine is a small script, and so is anything that flies"} },
    .{ .key = "dimensions", .says = &.{ "zigame makes both", "for the whole project" } },
    .{ .key = "fighting", .says = &.{"an opponent the computer plays is a script the agent adds"}, .never = &.{"a friend, the computer"} },
    .{ .key = "planets", .says = &.{"a script can heap ground up"}, .never = &.{"build on it"} },
    .{ .key = "faults", .says = &.{"opens the list of what can be drawn"}, .never = &.{"button in the tool bar draws"} },
    .{ .key = "packages", .says = &.{"one that comes with zigame: " ++ packages.entries.builtin_scheme ++ "coins"} },
    .{ .key = "updates", .says = &.{"unless a package manager installed it"} },
    .{ .key = "terminal", .says = &.{"Almost everything the editor does"} },
    .{ .key = "tripo", .says = &.{"waits for your yes, unless you told zigame not to ask"} },
    .{ .key = "saving", .says = &.{"as long as git, a free program, is on the computer"} },
    .{ .key = "together", .says = &.{"kept by git, a free program"} },
    // Nobody knows the glibc they have.
    .{ .key = "systems", .says = &.{"Ubuntu 22.04, Linux Mint 21, Debian 12, Fedora 36, or newer"}, .never = &.{"glibc"} },
    .{ .key = "phones", .says = &.{ "Safari on iOS 26", "Android 12" } },
    // What people look for and zigame has not.
    .{ .key = "two_d", .says = &.{"zigame has no paint tool"} },
    .{ .key = "import", .says = &.{ "not PSD", "not MP3" } },
    .{ .key = "materials", .says = &.{"there is no shader graph"} },
    .{ .key = "record", .says = &.{"MP4 or AVI, not GIF"} },
    .{ .key = "bounced_light", .says = &.{ "a room without a window or a lamp is dark", "smaller than about a computer screen, as a strip or a bulb, needs a Light beside it" } },
    .{ .key = "agent", .says = &.{"The Stop button in the message box, or Esc there, ends a turn"} },
    .{ .key = "trouble", .says = &.{ "install the newest one", "More info, then Run anyway", "a PC with Smart App Control on refuses an unsigned one", "Settings → Updates goes back", "no update touches a project" }, .never = &.{"as it is not signed"} },
    // Every folder that is left, on each system ("Removing zigame" in docs/PACKAGING.md).
    .{ .key = "remove", .says = &.{ "Your projects stay", "%APPDATA%\\zigame and %LOCALAPPDATA%\\zigame on Windows", "~/.config, ~/.local and ~/Library on a Mac", "~/.config, ~/.local and ~/.cache on Linux" } },
    // As the makers' terms had it when it was read (`facts.zig`).
    .{ .key = "children", .says = &.{ "The agent is another company's", "Claude is for adults, ChatGPT from 13 years on with a parent's yes" } },
    .{ .key = "school", .says = &.{ "from 13 years on with a parent's yes", "With git, a free program, /history shows every step" } },
};

const players_said = std.fmt.comptimePrint("Up to {d} players in a match, or {d} if you ask the agent for it", .{ net.input_links.max_players, net.session.max_peers });

/// Whether the row or the fact called `key` says `words` in what a person reads.
fn told(key: []const u8, words: []const u8) bool {
    if (facts.find(key)) |fact| return has(fact.answer, words);
    for (features.all) |*feature| {
        if (std.mem.eql(u8, feature.key, key)) return has(feature.name, words) or has(feature.what, words) or has(feature.how, words);
    }
    return false;
}

test "facts and features: a text says what holds it back, and no more than is so" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (as_it_is) |row| {
        for (row.says) |words| if (!told(row.key, words)) try problems.add("{s} does not say \"{s}\"", .{ row.key, words });
        for (row.never) |words| if (told(row.key, words)) try problems.add("{s} says \"{s}\", which is not so", .{ row.key, words });
    }
    try testing.expect(packages.builtin.fromUrl(packages.entries.builtin_scheme ++ "coins") != null);
    try problems.none();
}
