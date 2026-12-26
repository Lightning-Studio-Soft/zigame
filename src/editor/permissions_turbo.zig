//! **Settings → Permissions → Turbo mode** (the rules are `agent/turbo.zig`). Turbo mode's switch lives here, "a list of Turbo policies with Turn on",
//! and `/turbo` stays. The section shows:
//!
//! - **the current state**: off, on between runs, or a run going with its
//!   time, money (Codex: tokens) and refusals left, from the chat's own
//!   Turbo mode;
//! - **each policy** — the built-in `safe`, then the person's
//!   `turbo/<name>.json` files — with what it allows, what runs as the
//!   person, that everything else is refused, its limits and where it may
//!   run, and **Turn on** (**Turn off** on the one that is on). One that does
//!   not load shows `zigame turbo check`'s words and no way on; so does one
//!   whose `projects` leave this project out. Next to a money limit, what
//!   Codex does with it: it reports no money, so the run goes on, held to
//!   its time and tokens;
//! - **where the files are**, and a **copy of safe** under a new name: a
//!   file the person then edits (`turbo.newFromSafe`, `zigame turbo new`).
//!
//! Turbo mode is the chat's (`chat_turbo.zig`): a click only asks, and the
//! shell carries the ask across between frames with the chat's state back
//! (`Shell.handOverSheets`: `takeRequest`, `answered`, `now`), the way
//! the Agent page's "Sign in again…" crosses. The policies are read when the page
//! opens and after a change, never on the draw path. Nothing here is the
//! project's: the files are the person's, outside every project.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const settings_rows = @import("settings_rows.zig");
const fitText = @import("chat_mentions.zig").fitText;
const page_mod = @import("permissions_settings_page.zig");
const turbo = @import("../agent/turbo.zig");
const turbo_report = @import("../agent/turbo_report.zig");
const turbo_run = @import("../agent/turbo_run.zig");

const Allocator = std.mem.Allocator;

/// Policies drawn at most; the rest are counted (`zigame turbo ls` lists all).
pub const max_rows: usize = 8;

/// The tags a test clicks and looks for.
pub const on_tags = rowTags("permissions.turbo.on");
/// Turn off, on the row of the policy that is on (or under the state line
/// when that policy is no longer in the list).
pub const off_tag = "permissions.turbo.off";
/// The line saying what Turbo mode is doing now.
pub const state_tag = "permissions.turbo.state";
/// What the chat said to the last Turn on or Turn off.
pub const note_tag = "permissions.turbo.note";
/// A row that cannot be turned on: why (a policy that does not load: `check`'s words).
pub const blocked_tags = rowTags("permissions.turbo.blocked");
/// A row's money limit under Codex.
pub const money_tags = rowTags("permissions.turbo.money");
/// A policy's whole block: its name and button, rules, limits and notes.
pub const policy_tags = rowTags("permissions.turbo.policy");
/// Where the policy files are.
pub const where_tag = "permissions.turbo.where";
/// Why Turbo mode cannot go on under a CLI without
/// `Capabilities.approvals_via_mcp`, after the CLI's name.
pub const no_bridge_reason = "has no approval bridge, so nothing could answer for you (Claude Code, Codex, Gemini CLI and Antigravity CLI have one)";
/// …and under one without `Capabilities.exact_calls`.
pub const inexact_reason = "says what a call will do in a line of text, not with its exact arguments, so no policy could check it (Claude Code, Codex and Antigravity CLI give them)";
/// The copy's name, its button, and what the copy did.
pub const name_tag = "permissions.turbo.name";
pub const copy_tag = "permissions.turbo.copy";
pub const copy_note_tag = "permissions.turbo.copy-note";

fn rowTags(comptime prefix: []const u8) [max_rows][]const u8 {
    var tags: [max_rows][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}-{d}", .{ prefix, index });
    return tags;
}

/// **The chat's Turbo mode as the page shows it**, handed over by the shell
/// every frame (`chat_turbo.snapshot`). No pointers: it outlives nothing.
pub const Now = struct {
    /// The chat hosts an agent (a demo pane has none).
    agent: bool = false,
    /// Its CLI has an approval bridge, so a policy can answer for the person.
    bridge: bool = false,
    /// Its prompts carry the call's exact arguments (Gemini's do not), so a
    /// policy checks the call and not a description of it.
    exact_calls: bool = true,
    /// It reports money (Claude Code); false: the others, held to time and tokens.
    reports_cost: bool = true,
    cli_buffer: [32]u8 = undefined,
    cli_len: usize = 0,
    /// Turbo mode is on, under `policyName()`.
    on: bool = false,
    policy_buffer: [turbo.max_name_bytes]u8 = undefined,
    policy_len: usize = 0,
    status: ?turbo_run.Status = null,

    pub fn cliName(self: *const Now) []const u8 {
        return self.cli_buffer[0..self.cli_len];
    }

    pub fn policyName(self: *const Now) []const u8 {
        return self.policy_buffer[0..self.policy_len];
    }

    pub fn setCli(self: *Now, name: []const u8) void {
        self.cli_len = @min(name.len, self.cli_buffer.len);
        @memcpy(self.cli_buffer[0..self.cli_len], name[0..self.cli_len]);
    }

    pub fn setPolicy(self: *Now, name: []const u8) void {
        self.policy_len = @min(name.len, self.policy_buffer.len);
        @memcpy(self.policy_buffer[0..self.policy_len], name[0..self.policy_len]);
    }
};

/// **What a click asked the chat**: Turn on under a policy, or Turn off.
pub const Request = struct {
    on: bool,
    name_buffer: [turbo.max_name_bytes]u8 = undefined,
    name_len: usize = 0,

    pub fn name(self: *const Request) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    pub fn turnOn(policy: []const u8) Request {
        var request: Request = .{ .on = true };
        request.name_len = @min(policy.len, request.name_buffer.len);
        @memcpy(request.name_buffer[0..request.name_len], policy[0..request.name_len]);
        return request;
    }
};

/// A line of words the section keeps between frames (the draw never allocates).
const Note = struct {
    text: [400]u8 = undefined,
    len: usize = 0,
    problem: bool = false,

    fn set(self: *Note, problem: bool, comptime format: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.text, format, args) catch blk: {
            // Too long for the line: as much as fits, cut on a whole character.
            var writer: std.Io.Writer = .fixed(&self.text);
            writer.print(format, args) catch {};
            break :blk self.text[0..utf8Floor(writer.buffered(), self.text.len)];
        };
        self.len = written.len;
        self.problem = problem;
    }

    fn slice(self: *const Note) []const u8 {
        return self.text[0..self.len];
    }
};

fn utf8Floor(text: []const u8, limit: usize) usize {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

pub const Section = struct {
    /// The policies `read` found (`turbo.list`): on the heap, allocated when
    /// the page opens or after a change, freed by the next read and `deinit`.
    listed: []turbo.Listed = &.{},
    listed_allocator: ?Allocator = null,
    /// The folder policies are read from and copied into, when not this
    /// user's own (`turbo.policiesDir`): a test's sandbox.
    folder: ?[]const u8 = null,
    /// The folder the last read used (owned), shown as where the files are.
    dir: ?[]u8 = null,
    /// The chat's Turbo mode, this frame (the shell's hand-over).
    now: Now = .{},
    /// A click's ask, for the shell to carry to the chat.
    request: ?Request = null,
    /// What the chat answered the last ask.
    note: Note = .{},
    /// The copy's name, and what the last copy did.
    typed: [turbo.max_name_bytes + 1]u8 = @splat(0),
    field_focused: bool = false,
    copy_note: Note = .{},

    pub fn deinit(self: *Section) void {
        self.freeList();
        if (self.listed_allocator) |owner| if (self.dir) |path| owner.free(path);
        self.dir = null;
        self.listed_allocator = null;
    }

    fn freeList(self: *Section) void {
        if (self.listed_allocator) |owner| if (self.listed.len > 0) turbo.freeList(owner, self.listed);
        self.listed = &.{};
    }

    /// **Read the policies** (the page's open, and after every change).
    pub fn read(self: *Section, allocator: Allocator, io: std.Io) void {
        self.deinit();
        self.listed_allocator = allocator;
        self.dir = if (self.folder) |path| allocator.dupe(u8, path) catch null else turbo.policiesDir(allocator);
        self.listed = turbo.list(allocator, io, self.dir) catch &.{};
    }

    /// The page opened fresh: the last answers and a half-typed name go (the
    /// page's `show` reads the policies again).
    pub fn forget(self: *Section) void {
        self.note = .{};
        self.copy_note = .{};
        self.typed = @splat(0);
        self.request = null;
    }

    /// Every policy read, drawn or not.
    pub fn rows(self: *const Section) []const turbo.Listed {
        return self.listed;
    }

    /// The row of the policy called `name`.
    pub fn indexOf(self: *const Section, name: []const u8) ?usize {
        for (self.listed, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, name)) return index;
        }
        return null;
    }

    /// The ask a click left, taken once (`Shell.handOverSheets`).
    pub fn takeRequest(self: *Section) ?Request {
        const request = self.request;
        self.request = null;
        return request;
    }

    /// **What the chat answered** (the shell, right after `takeRequest`):
    /// its own words, so the page says what the chat says.
    pub fn answered(self: *Section, said: []const u8) void {
        self.note.set(false, "{s}", .{said});
    }

    /// What the chat said to the last Turn on or Turn off ("" before one).
    pub fn noteText(self: *const Section) []const u8 {
        return self.note.slice();
    }

    /// What the last copy did ("" before one), and whether it failed.
    pub fn copyNote(self: *const Section) []const u8 {
        return self.copy_note.slice();
    }

    pub fn copyFailed(self: *const Section) bool {
        return self.copy_note.problem;
    }

    /// What the copy's field holds, trimmed.
    pub fn typedName(self: *const Section) []const u8 {
        return std.mem.trim(u8, std.mem.sliceTo(&self.typed, 0), " \t");
    }

    pub fn setTyped(self: *Section, name: []const u8) void {
        self.typed = @splat(0);
        const length = @min(name.len, self.typed.len - 1);
        @memcpy(self.typed[0..length], name[0..length]);
    }

    /// Whether Turbo mode is on under the policy of row `index`.
    pub fn isOn(self: *const Section, index: usize) bool {
        return self.now.on and std.mem.eql(u8, self.now.policyName(), self.listed[index].name);
    }

    // ─── The words ──────────────────────────────────────────────────────────

    /// **The state line**: off (and why it cannot go on), on between runs, or
    /// the run going.
    pub fn stateText(self: *const Section, buffer: []u8) []const u8 {
        const now = &self.now;
        if (!now.agent) return "Off. Turbo mode needs the agent, and this chat has none.";
        if (!now.bridge) return std.fmt.bufPrint(buffer, "Off. {s} " ++ no_bridge_reason ++ ".", .{now.cliName()}) catch "Off.";
        if (!now.exact_calls) return std.fmt.bufPrint(buffer, "Off. {s} " ++ inexact_reason ++ ".", .{now.cliName()}) catch "Off.";
        if (!now.on) return "Off: every prompt raises a card. Turn on a policy below, and the next message you send starts a run that no one answers.";
        const status = now.status orelse return std.fmt.bufPrint(buffer, "On under '{s}'.", .{now.policyName()}) catch "On.";
        if (!status.running) {
            var ended_buffer: [96]u8 = undefined;
            const ended = if (status.last_end) |end| std.fmt.bufPrint(&ended_buffer, " The last run ended: {s}.", .{end.text()}) catch "" else "";
            return std.fmt.bufPrint(buffer, "On under '{s}': no one is asked, and the next message you send starts a run.{s}", .{ now.policyName(), ended }) catch "On.";
        }
        const minutes_left = @divFloor(status.ms_left + 59_999, 60_000);
        var spent_buffer: [48]u8 = undefined;
        var tokens_buffer: [32]u8 = undefined;
        const spent = if (now.reports_cost)
            std.fmt.bufPrint(&spent_buffer, "${d:.2} spent", .{status.cost_usd}) catch ""
        else
            std.fmt.bufPrint(&spent_buffer, "{s} tokens", .{grouped(&tokens_buffer, status.tokens)}) catch "";
        return std.fmt.bufPrint(buffer, "A run is going under '{s}': {d} min left, {s}, {d} turns, {d} refused.", .{ now.policyName(), minutes_left, spent, status.turns, status.refused }) catch "A run is going.";
    }

    /// **Why row `index` cannot be turned on**, or null when it can: no
    /// agent or no bridge (the state line says so), a policy that does not
    /// load (`zigame turbo check`'s words), or one whose `projects` leave
    /// `project_root` out.
    pub fn blockedText(self: *const Section, buffer: []u8, index: usize, project_root: []const u8) ?[]const u8 {
        const entry = &self.listed[index];
        if (entry.problem) |problem| return problem;
        const policy = if (entry.policy) |*found| found else return "It does not load.";
        if (!policy.coversProject(project_root)) return std.fmt.bufPrint(buffer, "Not for this project: its \"projects\" do not name {s}.", .{project_root}) catch "Not for this project: its \"projects\" do not name it.";
        if (!self.now.agent or !self.now.bridge or !self.now.exact_calls) return "";
        return null;
    }

    /// **What row `index` allows and refuses**, at a glance.
    pub fn rulesText(self: *const Section, buffer: []u8, index: usize) []const u8 {
        const policy = if (self.listed[index].policy) |*found| found else return "";
        var writer: std.Io.Writer = .fixed(buffer);
        if (policy.allow.len == 0) {
            writer.writeAll("Allows nothing beyond what never asks") catch {};
        } else {
            writer.writeAll("Allows ") catch {};
            names(&writer, policy.allow);
        }
        if (policy.code_as_you.len == 0) {
            writer.writeAll(". Runs no code as you (Bash and the like are refused)") catch {};
        } else {
            writer.writeAll(". Runs code as you: ") catch {};
            names(&writer, policy.code_as_you);
        }
        writer.writeAll(". Refuses everything else that would ask, and the agent is told why.") catch {};
        return writer.buffered();
    }

    /// **Row `index`'s limits and where it may run.**
    pub fn limitsText(self: *const Section, buffer: []u8, index: usize) []const u8 {
        const policy = if (self.listed[index].policy) |*found| found else return "";
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print("At most {d} min", .{policy.max_minutes}) catch {};
        if (policy.max_cost_usd) |cost| writer.print(", ${d:.2}", .{cost}) catch {};
        var tokens_buffer: [32]u8 = undefined;
        if (policy.max_tokens) |tokens| writer.print(", {s} tokens", .{grouped(&tokens_buffer, tokens)}) catch {};
        writer.print(", {d} turns", .{policy.max_turns}) catch {};
        const anywhere = for (policy.projects) |pattern| {
            if (std.mem.eql(u8, pattern, "*")) break true;
        } else false;
        if (anywhere) {
            writer.writeAll("; any project.") catch {};
        } else {
            writer.print("; {d} project folder{s}.", .{ policy.projects.len, if (policy.projects.len == 1) "" else "s" }) catch {};
        }
        return writer.buffered();
    }

    /// **Next to a money limit: what Codex does with it.** It reports no
    /// money, so the limit cannot apply: the run goes on, held to its time
    /// and tokens. Null for a policy with no money limit.
    pub fn moneyNote(self: *const Section, buffer: []u8, index: usize) ?[]const u8 {
        const policy = if (self.listed[index].policy) |*found| found else return null;
        const cost = policy.max_cost_usd orelse return null;
        var tokens_buffer: [32]u8 = undefined;
        var held_buffer: [64]u8 = undefined;
        const held = if (policy.max_tokens) |tokens|
            std.fmt.bufPrint(&held_buffer, "its {d} min and {s} tokens", .{ policy.max_minutes, grouped(&tokens_buffer, tokens) }) catch "its time and tokens"
        else
            std.fmt.bufPrint(&held_buffer, "its {d} min alone (it sets no token limit)", .{policy.max_minutes}) catch "its time";
        if (self.now.agent and self.now.bridge and !self.now.reports_cost) {
            return std.fmt.bufPrint(buffer, "{s} reports no money, so ${d:.2} cannot apply here: a run goes on, held to {s}.", .{ self.now.cliName(), cost, held }) catch null;
        }
        return std.fmt.bufPrint(buffer, "${d:.2} is Claude Code's own count. Under Codex, which reports no money, it cannot apply: a run goes on, held to {s}.", .{ cost, held }) catch null;
    }

    /// **Where the person's policies are**, and what to do with one.
    pub fn whereText(self: *const Section, buffer: []u8) []const u8 {
        const folder = self.dir orelse return "This computer names no config folder, so safe is the only policy here.";
        return std.fmt.bufPrint(buffer, "Your policies are files in {s}, one <name>.json each. A copy of safe below, called night or weekend, is one to edit; `zigame turbo check <name>` says what a policy allows, or why it does not load.", .{folder}) catch "Your policies are files in your config folder.";
    }

    // ─── The draw ───────────────────────────────────────────────────────────

    /// **The section**, at the end of the page's scrolling list. Answers
    /// what was clicked; the page acts on it after its scroll area closes.
    pub fn draw(self: *Section, project_root: []const u8) ?Click {
        const theme = ds.tokens.current;
        var clicked: ?Click = null;
        var card = settings_rows.card(@src(), 205, "Turbo mode (no one at the keyboard)");
        defer card.end();
        card.setting = .turbo;
        card.note(@src(), 40, "For a run nobody watches: a policy answers every prompt, the agent decides its own questions and writes why in DESIGN.md, and the run ends at the policy's limits. The chat's /turbo does the same.", chrome.onGlass(.weak), null);
        var state_buffer: [320]u8 = undefined;
        card.note(@src(), 41, self.stateText(&state_buffer), if (self.now.on) theme.accent else chrome.onGlass(.primary), state_tag);
        if (self.note.len > 0) card.note(@src(), 42, self.note.slice(), chrome.onGlass(.weak), note_tag);
        // The policy that is on, no longer in the list (its file went): its
        // Turn off stays reachable.
        if (self.now.on and self.indexOf(self.now.policyName()) == null) {
            const group = card.open(@src(), 500);
            defer group.deinit();
            var line = page_mod.row(@src(), 500, layout.control_height);
            defer line.deinit();
            ds.spacer(@src());
            if (actionButton("Turn off", off_tag, 0, false)) clicked = .off;
        }

        const shown = @min(self.listed.len, max_rows);
        for (0..shown) |index| {
            if (self.drawPolicy(&card, index, project_root)) |click| clicked = click;
        }
        if (self.listed.len > shown) {
            var more_buffer: [96]u8 = undefined;
            card.note(@src(), 43, std.fmt.bufPrint(&more_buffer, "and {d} more (`zigame turbo ls` lists them all)", .{self.listed.len - shown}) catch "and more", chrome.onGlass(.weak), null);
        }
        var never_buffer: [256]u8 = undefined;
        card.note(@src(), 44, std.fmt.bufPrint(&never_buffer, "Never, whatever a policy says: {s}.", .{turbo_report.never_text}) catch "", chrome.onGlass(.weak), null);

        var where_buffer: [std.Io.Dir.max_path_bytes + 200]u8 = undefined;
        card.note(@src(), 45, self.whereText(&where_buffer), chrome.onGlass(.primary), where_tag);
        if (self.drawCopy(&card)) clicked = .copy;
        if (self.copy_note.len > 0) card.note(@src(), 46, self.copy_note.slice(), if (self.copy_note.problem) theme.destructive else chrome.onGlass(.weak), copy_note_tag);
        return clicked;
    }

    /// One policy: its name and its button, then its rules, limits and the
    /// Codex money note, or why it cannot be turned on.
    fn drawPolicy(self: *Section, card: *settings_rows.Card, index: usize, project_root: []const u8) ?Click {
        const theme = ds.tokens.current;
        const entry = &self.listed[index];
        const on = self.isOn(index);
        var blocked_buffer: [std.Io.Dir.max_path_bytes + 80]u8 = undefined;
        const blocked = self.blockedText(&blocked_buffer, index, project_root);
        var clicked: ?Click = null;
        {
            // A group per policy, so its words are not a column of its rows
            // (`ui_lint` → column).
            const padded = card.open(@src(), index);
            defer padded.deinit();
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = index, .expand = .horizontal, .tag = policy_tags[index] });
            defer group.deinit();
            {
                var line = page_mod.row(@src(), 600 + index, layout.control_height);
                defer line.deinit();
                const name_font = ds.fontMono(theme.font_size_md);
                var title_buffer: [turbo.max_name_bytes + 32]u8 = undefined;
                const title = std.fmt.bufPrint(&title_buffer, "{s}{s}", .{ entry.name, if (on) " · on" else if (entry.built_in) " · built in" else "" }) catch entry.name;
                // A narrow page has no room for the button beside the name.
                const beside = if (settings_rows.narrow()) 0 else buttonWidth() + layout.snap(theme.space_sm);
                const room = layout.snapDown(@max(0, line.data().contentRect().w - beside - 12));
                var fitted_buffer: [turbo.max_name_bytes + 40]u8 = undefined;
                dvui.labelNoFmt(@src(), fitText(name_font, title, room, &fitted_buffer), .{}, .{
                    .id_extra = index,
                    .gravity_y = 0.5,
                    .font = name_font,
                    .color_text = .{ .color = if (on) theme.accent else chrome.onGlass(.primary) },
                });
                if (settings_rows.narrow()) page_mod.nextRow(&line, @src(), 610 + index) else ds.spacer(@src());
                if (on) {
                    if (actionButton("Turn off", off_tag, index, false)) clicked = .off;
                } else {
                    if (actionButton("Turn on", on_tags[index], index, blocked != null)) clicked = .{ .on = index };
                }
            }
            if (entry.policy == null) {
                // `zigame turbo check <name>`'s own words.
                tagged(@src(), 50 + index, blocked orelse "", theme.destructive, blocked_tags[index]);
                return clicked;
            }
            var rules_buffer: [512]u8 = undefined;
            page_mod.words(@src(), 60 + index, self.rulesText(&rules_buffer, index), chrome.onGlass(.primary));
            var limits_buffer: [160]u8 = undefined;
            page_mod.words(@src(), 70 + index, self.limitsText(&limits_buffer, index), chrome.onGlass(.weak));
            var money_buffer: [256]u8 = undefined;
            if (self.moneyNote(&money_buffer, index)) |note| tagged(@src(), 80 + index, note, chrome.onGlass(.weak), money_tags[index]);
            if (blocked) |why| if (why.len > 0) tagged(@src(), 90 + index, why, theme.destructive, blocked_tags[index]);
        }
        return clicked;
    }

    /// The copy's field and its button. Answers whether a copy was asked
    /// (the button, or Enter in the field).
    fn drawCopy(self: *Section, card: *settings_rows.Card) bool {
        const group = card.open(@src(), 700);
        defer group.deinit();
        var line = page_mod.row(@src(), 700, layout.control_height);
        defer line.deinit();
        var pressed = self.nameField();
        if (settings_rows.narrow()) page_mod.nextRow(&line, @src(), 701);
        if (ds.button(@src(), "Copy safe").tag(copy_tag).size(.sm).gravityY(0.5).disabled(self.typedName().len == 0).draw()) pressed = true;
        return pressed;
    }

    /// The copy's name: a text entry like Add's (`Page.nameField`). Answers
    /// whether Enter was pressed in it.
    fn nameField(self: *Section) bool {
        const theme = ds.tokens.current;
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5 });
        defer cell.deinit();
        var options = ds.textInput(@src(), &self.typed).size(.sm).expand(.horizontal).inputOpts(if (self.field_focused) theme.accent else theme.border_input);
        options.gravity_y = 0.5;
        options.margin = .{};
        options.expand = .horizontal;
        // On the entry itself, so a test sees the keyboard reach it.
        options.tag = name_tag;
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{
            .text = .{ .buffer = &self.typed },
            .placeholder = "A name for your copy…",
            .placeholder_color = theme.text_ghost,
            .focus_border = false,
        }, options);
        var entered = false;
        for (dvui.events()) |*event| {
            if (!entry.matchEvent(event)) continue;
            if (event.evt == .key) {
                const key = event.evt.key;
                if (key.code == .enter or key.code == .kp_enter) {
                    event.handle(@src(), entry.data());
                    if (key.action == .down) entered = true;
                    continue;
                }
            }
            entry.processEvent(event);
        }
        entry.draw();
        self.field_focused = if (dvui.focusedWidgetId()) |id| id == entry.data().id else false;
        entry.deinit();
        return entered;
    }

    // ─── What a click does ──────────────────────────────────────────────────

    /// **Act on a click** (the page, after its scroll area): Turn on and Turn
    /// off are asked of the chat; a copy is made here. Answers the words for
    /// the status strip when a file was made.
    pub fn act(self: *Section, allocator: Allocator, io: std.Io, click: Click) ?[]const u8 {
        switch (click) {
            .on => |index| {
                if (index >= self.listed.len) return null;
                self.request = Request.turnOn(self.listed[index].name);
                return null;
            },
            .off => {
                self.request = .{ .on = false };
                return null;
            },
            .copy => return self.copy(allocator, io),
        }
    }

    fn copy(self: *Section, allocator: Allocator, io: std.Io) ?[]const u8 {
        const typed = self.typedName();
        if (typed.len == 0) {
            self.copy_note.set(true, "Type a name for the copy first.", .{});
            return null;
        }
        var name_buffer: [turbo.max_name_bytes + 1]u8 = undefined;
        const name = name_buffer[0..typed.len];
        @memcpy(name, typed);
        var made = turbo.newFromSafe(allocator, io, self.dir, name) catch {
            self.copy_note.set(true, "Out of memory: no copy was made.", .{});
            return null;
        };
        defer made.deinit(allocator);
        switch (made) {
            .problem => |problem| {
                self.copy_note.set(true, "No copy made: {s}.", .{problem});
                return null;
            },
            .made => |path| {
                self.read(allocator, io);
                self.typed = @splat(0);
                self.copy_note.set(false, "Made {s}, a copy of safe. Edit it, then Turn on '{s}' above.", .{ path, name });
                return self.copy_note.slice();
            },
        }
    }
};

/// What a frame of the section asked for.
pub const Click = union(enum) {
    /// Turn on the policy of this row.
    on: usize,
    off,
    copy,
};

/// Turn on and Turn off, one width row after row so they line up (`ui_lint`
/// → column) whichever a row has.
fn actionButton(label: []const u8, tag: []const u8, index: usize, disabled: bool) bool {
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .gravity_y = 0.5, .min_size_content = .{ .w = buttonWidth() }, .max_size_content = .{ .w = buttonWidth(), .h = dvui.max_float_safe } });
    defer cell.deinit();
    return ds.button(@src(), label).idExtra(index).tag(tag).size(.sm).variant(.outlined).expand(.horizontal).gravityY(0.5).disabled(disabled).draw();
}

/// The wider of the two labels, with the button's own padding.
fn buttonWidth() f32 {
    const theme = ds.tokens.current;
    const font = ds.fontBold(theme.font_size_sm);
    return layout.snap(@max(font.textSize("Turn off").w, font.textSize("Turn on").w) + 2 * layout.snap(theme.space_md) + layout.snap(theme.space_xs));
}

fn names(writer: *std.Io.Writer, list: []const []const u8) void {
    for (list, 0..) |name, index| writer.print("{s}{s}", .{ if (index == 0) "" else ", ", name }) catch {};
}

/// `20000000` as `20,000,000`.
pub fn grouped(buffer: []u8, value: u64) []const u8 {
    var digits_buffer: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buffer, "{d}", .{value}) catch return "";
    var writer: std.Io.Writer = .fixed(buffer);
    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) writer.writeByte(',') catch {};
        writer.writeByte(digit) catch {};
    }
    return writer.buffered();
}

/// Words that wrap, tagged so a dump and a test can find them.
fn tagged(src: std.builtin.SourceLocation, id_extra: usize, value: []const u8, color: dvui.Color, tag: []const u8) void {
    settings_rows.words(src, id_extra, value, color, tag);
}

test "grouped puts a comma every three digits" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("20,000,000", grouped(&buffer, 20_000_000));
    try std.testing.expectEqualStrings("999", grouped(&buffer, 999));
    try std.testing.expectEqualStrings("1,000", grouped(&buffer, 1000));
    try std.testing.expectEqualStrings("0", grouped(&buffer, 0));
}

test {
    _ = @import("permissions_turbo_tests.zig");
}
