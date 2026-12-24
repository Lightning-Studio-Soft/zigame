//! **How the agents stand, in a terminal**: what `zigame agent-setup` and
//! `zigame doctor` print. The words are the setup card's (`setup.zig`,
//! `setup_offers.zig`, `setup_trouble.zig`), so a person reads one thing whichever
//! door they come through.
const std = @import("std");
const api = @import("api.zig");
const maker_install = @import("maker_install.zig");
const setup = @import("setup.zig");
const setup_offers = @import("setup_offers.zig");
const setup_trouble = @import("setup_trouble.zig");

const Writer = std.Io.Writer;
const Computer = setup.Computer;

/// The word a command takes for `provider`: `zigame agent-setup codex`.
pub fn word(provider: api.Provider) []const u8 {
    return @tagName(provider);
}

/// `word`, read back.
pub fn providerOf(text: []const u8) ?api.Provider {
    // The program's own name is a word somebody types too.
    if (std.ascii.eqlIgnoreCase(text, "agy")) return .antigravity;
    if (std.ascii.eqlIgnoreCase(text, "chatgpt")) return .codex;
    for (std.enums.values(api.Provider)) |provider| if (std.ascii.eqlIgnoreCase(text, word(provider))) return provider;
    return null;
}

/// Every agent the editor offers, one a line, and Git.
pub fn writeList(out: *Writer, computer: *const Computer) Writer.Error!void {
    for (api.offered_providers) |provider| {
        const agent = computer.of(provider);
        try out.print("  {s:<16} {s}", .{ setup_offers.of(provider).name, agent.condition.words() });
        if (agent.found.version) |version| try out.print(", {s}", .{version});
        if (agent.found.executable orelse agent.found.other_program) |path| try out.print(" ({s})", .{path});
        try out.writeAll("\n");
    }
    try out.print("  {s:<16} {s}\n", .{ "Git", if (computer.git.works()) "ready" else if (computer.git == .does_not_start) "does not start" else "not installed" });
}

/// What comes next, for `chosen` or for the computer as it is. Somebody who names an agent
/// that is not here asks about that one, whatever else is.
pub fn writeNext(out: *Writer, computer: *const Computer, chosen: ?api.Provider) Writer.Error!void {
    const is_missing = if (chosen) |provider| computer.of(provider).condition == .missing else false;
    if (is_missing) try writeOffer(out, chosen.?) else switch (computer.step(chosen)) {
        .use => |provider| {
            var buffer: [128]u8 = undefined;
            try out.print("{s}\n", .{setup.readyWords(&buffer, provider)});
        },
        .instead => |both| try out.print("{s} is not on this computer. {s} is, and it works.\n", .{ setup_offers.of(both.gone).name, setup_offers.of(both.provider).name }),
        .sign_in => |provider| try out.print("{s} is here and not signed in yet. This opens your browser for it:\n  zigame agent-setup {s} sign-in\n", .{ setup_offers.of(provider).name, word(provider) }),
        .repair => |what| {
            var buffer: [setup_trouble.max_sentence]u8 = undefined;
            const about = computer.about(what.provider);
            try writeTrouble(out, &buffer, what.trouble, about);
            if (about.by == .maker and what.trouble != .no_answer) try out.print("  zigame agent-setup {s} install\n", .{word(what.provider)});
        },
        .choose => {
            try out.print("{s}\n\n{s}\n", .{ setup_offers.what_is_an_agent, setup_offers.question });
            for (std.enums.values(setup_offers.Account)) |account| {
                const provider = account.provider();
                try out.print("  {s:<14} {s:<16} zigame agent-setup {s}\n", .{ account.label(), setup_offers.of(provider).name, word(provider) });
            }
        },
    }
    if (!computer.git.works()) try out.print("{s}\n  zigame agent-setup git\n", .{computer.git.words()});
}

/// One agent that is not here: what it costs, what would be run, and the command.
pub fn writeOffer(out: *Writer, provider: api.Provider) Writer.Error!void {
    const offer = setup_offers.of(provider);
    var buffer: [160]u8 = undefined;
    try out.print("{s}, by {s}. {s}", .{ offer.name, offer.maker, offer.price });
    const age = setup_offers.ageWords(&buffer, offer);
    if (age.len > 0) try out.print(" {s}", .{age});
    try out.print("\n{s}", .{setup_offers.checkedWords(&buffer, offer)});
    try out.print(" {s}\n", .{offer.page});
    var line: [320]u8 = undefined;
    try out.print("{s}\n", .{setup_offers.whatIsRun(&line, provider)});
    if (maker_install.recipe(provider) != null) try out.print("  zigame agent-setup {s} install\n", .{word(provider)});
}

/// A trouble, with the command that puts it right under it.
pub fn writeTrouble(out: *Writer, buffer: *[setup_trouble.max_sentence]u8, trouble: setup_trouble.Trouble, about: setup_trouble.About) Writer.Error!void {
    var here = about;
    here.again = "run this command again";
    try out.print("{s}\n", .{setup_trouble.sentence(buffer, trouble, here)});
    if (about.command.len > 0 and (trouble == .too_old or trouble == .does_not_start)) try out.print("  {s}\n", .{about.command});
}

/// The same for a program to read.
pub fn writeJson(out: *Writer, computer: *const Computer, chosen: ?api.Provider) std.json.Stringify.Error!void {
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("agents");
    try json.beginArray();
    for (api.offered_providers) |provider| {
        const agent = computer.of(provider);
        try json.beginObject();
        try json.objectField("agent");
        try json.write(word(provider));
        try json.objectField("name");
        try json.write(setup_offers.of(provider).name);
        try json.objectField("state");
        try json.write(@tagName(agent.condition));
        try json.objectField("path");
        try json.write(agent.found.executable orelse agent.found.other_program);
        try json.objectField("version");
        try json.write(agent.found.version);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("git");
    try json.write(computer.git.works());
    const step = computer.step(chosen);
    try json.objectField("next");
    try json.write(@tagName(step));
    try json.objectField("next_agent");
    try json.write(switch (step) {
        .use, .sign_in => |provider| word(provider),
        .instead => |both| word(both.provider),
        .repair => |what| word(what.provider),
        .choose => null,
    });
    try json.endObject();
    try out.writeAll("\n");
}

test {
    _ = @import("setup_report_tests.zig");
}
