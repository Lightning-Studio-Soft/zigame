//! **The first-open trust card** (docs/PRIVACY.md → "Trusting a project"; the rule).
//!
//! A project is something people clone, and opening one starts the person's
//! agent CLI in the folder — which, in `-p` mode, runs the folder's own
//! settings hooks with no dialog of its own. So the first time the editor opens a folder on this machine, and
//! again whenever what it could run has changed since it was trusted, the chat
//! shows this card BEFORE the agent CLI starts, saying in words what the
//! project could run (`project/trust.zig`):
//!
//! - **Trust this project** — remembered outside the project
//!   (`trusted_projects.zig`: the canonical path and the digest of what the
//!   card listed), the Session trusted (`Session.trustProject`: its native
//!   code built and loaded now), the CLI started with the project's settings;
//! - **Open without trusting** — nothing remembered (the next open asks
//!   again), the Session stays untrusted (no native code, no project tools),
//!   the CLI started with the project's own settings OFF
//!   (`api.SpawnConfig.project_settings`), or not at all when it cannot leave
//!   them off (`Capabilities.needs_trust`: the card and the note say so), and
//!   the title bar says "untrusted".
//!
//! Built from the design system's card, label and button; both buttons are
//! ordinary keyboard stops. Everything the card shows is worked out once, when
//! the prompt is made — the draw path formats nothing and allocates nothing.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_mod = @import("../agent/agent.zig");
const trust = @import("../project/trust.zig");
const trusted_projects = @import("trusted_projects.zig");
const agent_session = @import("agent_session.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.trust);

/// The card, by tag (a test finds it).
pub const card_tag = "trust.card";
/// **Trust this project**.
pub const accept_tag = "trust.accept";
/// **Open without trusting**.
pub const decline_tag = "trust.decline";

/// Most lines a group shows before "and N more".
pub const max_lines_per_group: usize = 6;

/// The person's answer.
pub const Choice = enum { trust, open_untrusted };

/// One group of the card: a heading and its lines.
pub const Section = struct {
    title: []const u8,
    /// The items, one per line, already cut to `max_lines_per_group`.
    body: []const u8,
};

/// How the card groups what `trust.scan` found.
const groups = [_]struct { title: []const u8, kinds: []const trust.Kind }{
    .{ .title = "Agent settings (.claude/, .codex/, .gemini/, .agents/)", .kinds = &.{ .hook, .agent_setting, .permission, .command, .codex_settings, .gemini_settings, .antigravity_settings } },
    .{ .title = "MCP servers (.mcp.json)", .kinds = &.{.mcp_server} },
    .{ .title = "Native code, outside the Lua sandbox", .kinds = &.{.native_code} },
    .{ .title = "Project tools (tools/*.lua)", .kinds = &.{.project_tool} },
    .{ .title = "Packages", .kinds = &.{.package} },
};

// What the scan finds and no group lists would run without the person reading
// of it, so a new kind does not compile until it is in one.
comptime {
    for (std.enums.values(trust.Kind)) |kind| {
        var listed: usize = 0;
        for (groups) |group| listed += @intFromBool(std.mem.indexOfScalar(trust.Kind, group.kinds, kind) != null);
        if (listed != 1) @compileError("the trust card must list " ++ @tagName(kind) ++ " in one group");
    }
}

/// What the card says above the list, for a folder never trusted here.
pub const unknown_sentence = "The agent starts in this folder, and what is listed below would run on this computer as you. Trust it only if you know where it came from.";
/// …and for one trusted before that lists something new now.
pub const changed_sentence = "This project changed since you trusted it: what is listed below is what it could run now.";
/// When the scan found nothing that runs on its own.
pub const nothing_sentence = "Nothing here runs code of its own: no settings hooks, no extra MCP servers, no native code, no project tools.";
/// Always said: what runs whatever the answer.
pub const sandbox_sentence = "Scripts and play tests (tests/*.lua) run in the Lua sandbox either way: no files, no processes, no network.";
/// What the second button means, before it is pressed.
pub const untrusted_sentence = "Open without trusting: the agent starts with this project's own settings off, its native code is not built, and its project tools are not offered.";

/// `untrusted_sentence` for the agent `provider`, which may not start then.
pub fn untrustedSentence(provider: ?agent_mod.Provider) []const u8 {
    const chosen = provider orelse return untrusted_sentence;
    return switch (chosen) {
        inline else => |known| if (comptime agent_mod.capabilitiesOf(known).needs_trust) comptime unstartedSentence(known) else untrusted_sentence,
    };
}

fn unstartedSentence(comptime provider: agent_mod.Provider) []const u8 {
    return "Open without trusting: " ++ agent_mod.capabilitiesOf(provider).display_name ++ " does not start, because it cannot leave this project's own settings off. Native code is not built, and project tools are not offered.";
}

/// The chat's note after **Trust this project**.
pub const trusted_note = "Trusted this project on this computer. Settings → Privacy lists it, with Remove.";
/// …when the trusted list could not be written (no config folder, a full disk).
pub const trusted_once_note = "Trusted this project for this session only: the trusted list could not be written, so it asks again next time.";
/// The chat's note after **Open without trusting**.
pub const untrusted_note = "Opened without trusting: the agent runs with this project's own settings off, its native code is not built and its project tools are not offered. It asks again next time.";
/// …when the agent does not start then: it says why itself, right after.
pub const unstarted_note = "Opened without trusting: this project's native code is not built and its project tools are not offered. It asks again next time.";

/// A folder's pending question: what it could run, where it stands, and
/// where the answer is kept. Heap-allocated; `destroy` frees it.
pub const Prompt = struct {
    allocator: Allocator,
    /// Owns `root`, `store_file` and every section's text.
    arena: std.heap.ArenaAllocator,
    report: trust.Report,
    /// `.unknown` or `.changed` (a trusted folder gets no prompt).
    standing: trusted_projects.Standing,
    /// The canonical project root.
    root: []const u8,
    /// The trusted list to record an answer in; null when there is none (a
    /// test build, a machine with no config folder): then nothing is kept.
    store_file: ?[]const u8,
    sections: []const Section,
    /// How many items the scan found.
    item_count: usize,

    /// The prompt for the folder at `root` against the list at `store_file`,
    /// or null when that list trusts it as it is now.
    pub fn forProject(allocator: Allocator, io: std.Io, root: []const u8, store_file: ?[]const u8) Allocator.Error!?*Prompt {
        var report = try trust.scan(allocator, io, root);
        errdefer report.deinit();
        const digest = report.digestHex();
        const standing = trusted_projects.standingIn(allocator, io, store_file, root, &digest);
        if (standing == .trusted) {
            report.deinit();
            return null;
        }
        const self = try allocator.create(Prompt);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .report = report,
            .standing = standing,
            .root = &.{},
            .store_file = null,
            .sections = &.{},
            .item_count = report.items.len,
        };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.root = try arena.dupe(u8, root);
        if (store_file) |file| self.store_file = try arena.dupe(u8, file);
        self.sections = try buildSections(arena, report.items);
        return self;
    }

    /// `forProject` against this user's own trusted list.
    pub fn forFolder(allocator: Allocator, io: std.Io, root: []const u8) Allocator.Error!?*Prompt {
        const file = trusted_projects.filePath(allocator);
        defer if (file) |path| allocator.free(path);
        return forProject(allocator, io, root, file);
    }

    pub fn destroy(self: *Prompt) void {
        const allocator = self.allocator;
        self.report.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// The sentence above the list.
    pub fn headline(self: *const Prompt) []const u8 {
        return if (self.standing == .changed) changed_sentence else unknown_sentence;
    }
};

/// The card's groups, in `groups` order, empty ones left out.
fn buildSections(arena: Allocator, items: []const trust.Item) Allocator.Error![]const Section {
    var sections: std.ArrayList(Section) = .empty;
    for (groups) |group| {
        var lines: std.Io.Writer.Allocating = .init(arena);
        var shown: usize = 0;
        var total: usize = 0;
        for (items) |item| {
            if (std.mem.indexOfScalar(trust.Kind, group.kinds, item.kind) == null) continue;
            total += 1;
            if (shown == max_lines_per_group) continue;
            if (shown > 0) lines.writer.writeByte('\n') catch return error.OutOfMemory;
            lines.writer.print("• {s}", .{item.text}) catch return error.OutOfMemory;
            shown += 1;
        }
        if (total == 0) continue;
        if (total > shown) lines.writer.print("\n• and {d} more", .{total - shown}) catch return error.OutOfMemory;
        try sections.append(arena, .{ .title = group.title, .body = lines.written() });
    }
    return sections.toOwnedSlice(arena);
}

/// Draw the card; the answer on the frame a button is pressed. `provider` is
/// the agent that would start.
pub fn draw(prompt: *const Prompt, provider: ?agent_mod.Provider) ?Choice {
    const theme = ds.tokens.current;
    var choice: ?Choice = null;
    var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = card_tag });
    defer frame.deinit();
    var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();
    // One text column: every line starts at the card's content edge (a
    // label's own inset would put the headings 6 px right of the paragraphs).
    ds.label(@src(), if (prompt.standing == .changed) "Trust this project again?" else "Trust this project?").style(.title).padding(0).draw();
    paragraph(@src(), 0, prompt.root, theme.text_muted, ds.fontMono(theme.font_size_sm));
    paragraph(@src(), 1, prompt.headline(), theme.text_secondary, ds.font(theme.font_size_md));

    if (prompt.sections.len == 0) {
        paragraph(@src(), 2, nothing_sentence, theme.text_secondary, ds.font(theme.font_size_md));
    }
    for (prompt.sections, 0..) |section, index| {
        var group = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .id_extra = index, .expand = .horizontal });
        defer group.deinit();
        // The folders by name: longer than the narrowest chat is wide.
        paragraph(@src(), index, section.title, theme.text_primary, ds.fontMedium(theme.font_size_md));
        paragraph(@src(), 16 + index, section.body, theme.text_secondary, ds.font(theme.font_size_md));
    }
    paragraph(@src(), 3, sandbox_sentence, theme.text_muted, ds.font(theme.font_size_md));
    paragraph(@src(), 4, untrustedSentence(provider), theme.text_muted, ds.font(theme.font_size_md));
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (ds.button(@src(), "Trust this project").variant(.filled).size(.sm).tag(accept_tag).draw()) choice = .trust;
        if (ds.button(@src(), "Open without trusting").variant(.outlined).size(.sm).tag(decline_tag).draw()) choice = .open_untrusted;
    }
    return choice;
}

/// Wrapped text, the first-run card's way (`chat_pane.drawProviderRow`).
fn paragraph(src: std.builtin.SourceLocation, id_extra: usize, text: []const u8, color: dvui.Color, font: dvui.Font) void {
    var layout = dvui.textLayout(src, .{ .break_lines = true }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
    });
    layout.addText(text, .{});
    layout.deinit();
}

/// **Apply the person's answer**: remember it (Trust only), make the Session
/// trusted (Trust only), and start the agent CLI either way — with the
/// project's own settings on or off (one that cannot leave them off says that
/// it does not start). Returns the chat's note.
pub fn answer(prompt: *const Prompt, choice: Choice, session: *Session, agent: ?*AgentSession) []const u8 {
    switch (choice) {
        .trust => {
            const digest = prompt.report.digestHex();
            const kept = trusted_projects.remember(prompt.allocator, session.io, prompt.store_file, prompt.root, &digest);
            session.trustProject();
            if (agent) |live| start(live, .trusted);
            log.info("{s}: trusted ({s})", .{ prompt.root, if (kept) "remembered" else "this session only" });
            return if (kept) trusted_note else trusted_once_note;
        },
        .open_untrusted => {
            if (agent) |live| start(live, .untrusted);
            log.info("{s}: opened without trusting", .{prompt.root});
            const starts = if (agent) |live| !live.capabilities().needs_trust else true;
            return if (starts) untrusted_note else unstarted_note;
        },
    }
}

/// Set the agent's trust and start it when it can start (a CLI was found
/// and the MCP server is up — the runtime's own condition).
fn start(live: *AgentSession, standing: agent_session.Trust) void {
    live.trust = standing;
    if (!live.available() or live.mcp_url == null) return;
    live.spawn() catch |err| log.err("agent not started: {s}", .{@errorName(err)});
}

test {
    _ = @import("trust_card_tests.zig");
}
