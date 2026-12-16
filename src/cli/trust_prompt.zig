//! **The command line asks before a project's own code runs**.
//! The editor asks on its trust card (docs/PRIVACY.md -> "Trusting
//! a project"); every other door — `zigame run`, `check`, `test`, `mcp`,
//! `screenshot`, `bench`, … — opens its session through `commands.zig`'s
//! `openSessionWith`, which opens UNtrusted (no native code built or loaded,
//! no project tools) and asks here before trusting. A folder this user already
//! trusts (same canonical path, same digest in the per-user `trusted.json`)
//! and a folder with nothing of its own to run are trusted without a word.
//!
//! Nobody at a terminal (a script, CI, a pipe) is never asked: it stays
//! untrusted and one line says how to trust it — `--trust` on the command, or
//! `zigame trust add <dir>`. Pure: the decision is `decide`, the question is
//! `ask` over any reader and writer (the tests hand it buffers).
const std = @import("std");
const trust = @import("../project/trust.zig");

/// Where the folder stands in this user's trusted list (the editor's own
/// `trusted_projects.Standing`, restated so this file stays core-tier).
pub const Standing = enum { unknown, trusted, changed };

pub const Facts = struct {
    /// How many things `trust.scan` found the folder could run.
    items: usize,
    standing: Standing,
    /// `--trust` on the command line, or `ZIGAME_TRUST=1`.
    flag: bool = false,
    /// Standard input is a terminal someone can answer at.
    interactive: bool = false,
};

pub const Decision = enum {
    /// Trusted as it is: already in the list, or nothing to run.
    trusted,
    /// `--trust`: trust it and remember it.
    trust_and_remember,
    /// Ask at the terminal (`ask`).
    ask,
    /// Nobody to ask: open untrusted and say how to trust it.
    untrusted,
};

pub fn decide(facts: Facts) Decision {
    if (facts.items == 0) return .trusted;
    if (facts.standing == .trusted) return .trusted;
    if (facts.flag) return .trust_and_remember;
    if (facts.interactive) return .ask;
    return .untrusted;
}

/// The heading of the question for a folder in `standing`.
pub fn heading(standing: Standing) []const u8 {
    return switch (standing) {
        .changed => "This project changed since you trusted it on this computer. What it could run now:",
        else => "This project is not trusted on this computer yet. What it could run, as you:",
    };
}

/// The line printed when nobody can be asked.
pub fn untrustedLine(writer: *std.Io.Writer, root: []const u8) std.Io.Writer.Error!void {
    try writer.print("zigame: {s} is not trusted on this computer: its native code is not built and its project tools are off. Trust it with `zigame trust add <dir>`, or run the command again with --trust.\n", .{root});
}

/// **Ask** whether to trust the folder at `root`: the list of what it could run
/// (`items`, from `trust.scan`), then "Trust this project? [y/N]" on `writer`,
/// and one line from `reader`. Only "y" or "yes" (any case) trusts; an empty
/// line, anything else, or the end of the input does not.
pub fn ask(reader: *std.Io.Reader, writer: *std.Io.Writer, root: []const u8, standing: Standing, items: []const trust.Item) std.Io.Writer.Error!bool {
    try writer.print("{s}\n  {s}\n", .{ heading(standing), root });
    const shown = @min(items.len, max_listed);
    for (items[0..shown]) |item| try writer.print("  - {s}  ({s})\n", .{ trust.shorten(item.text), item.file });
    if (items.len > shown) try writer.print("  … and {d} more\n", .{items.len - shown});
    try writer.writeAll("Scripts and play tests run in the Lua sandbox either way. Trust this project? [y/N] ");
    try writer.flush();
    const line = reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream, error.ReadFailed, error.StreamTooLong => return false,
    };
    const answer = std.mem.trim(u8, line, " \t\r");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

/// Lines of the list before "… and N more".
pub const max_listed: usize = 12;

test {
    _ = @import("trust_prompt_tests.zig");
}
