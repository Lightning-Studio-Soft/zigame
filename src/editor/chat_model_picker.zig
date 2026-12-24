//! **The agent and model picker** (docs/EDITOR.md → "Choosing the agent and
//! model"): a popover under the title bar's agent caption, opened by a click
//! on it, by the composer's model pill or by `Ctrl+Shift+M`. A rail of the
//! CLIs the editor offers; the chosen CLI's models, searchable, with "Show
//! more" for the ones it hides; the reasoning efforts the model takes; the
//! permission mode the editor already has, with what skipping means and the
//! way out while it is on; and "Plan first", where the CLI has a plan step.
//!
//! What it lists is what the CLI itself says it offers (`agent.models`):
//! Claude Code's `initialize` answer, Codex's catalog, Gemini's and
//! Antigravity's session. A
//! pick goes through the one op every door shares (`set_agent_model`), and
//! the session restarts the CLI on its own conversation once it is idle
//! (`AgentSession.followChoice`). A provider is switched as the old buttons
//! did (`switch_provider`), never during a turn.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_mod = @import("../agent/agent.zig");
const agent_api = @import("../agent/api.zig");
const models_mod = @import("../agent/models.zig");
const discover = @import("../agent/discover.zig");
const agent_session = @import("agent_session.zig");
const title_bar = @import("title_bar.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const chat_commands = @import("chat_commands.zig");
const chat_composer = @import("chat_composer.zig");
const model_names = @import("../agent/model_names.zig");
const permissions_skipped = @import("permissions_skipped.zig");
const account_choice = @import("account_choice.zig");
const account_mod = @import("../agent/account.zig");
const picker_accounts = @import("picker_accounts.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const AgentSession = agent_session.AgentSession;

const log = @import("../util/log.zig").scoped(.chat);

/// The title bar's agent caption, which opens the picker (`shell.zig`), by tag.
pub const caption_tag = "chrome.agent";

/// The popover's tag (`ds.chat.agentPicker`'s own).
pub const tag = "agent-picker";

/// The picker's parts, by the tags `ds.chat.agentPicker` gives them: the
/// rail's CLIs in `agent_api.offered_providers` order (each account of one that has several,
/// `picker_accounts.Rail`), the list's rows in the
/// order `rows` returns them, "Show more", the efforts ("Default" first), the
/// permission modes and the search field.
pub const provider_tags = ds.chat.agentPickerProviderTags[0..agent_api.offered_providers.len].*;
pub const model_tags = [_][]const u8{ "agent-picker.model.0", "agent-picker.model.1", "agent-picker.model.2", "agent-picker.model.3", "agent-picker.model.4", "agent-picker.model.5" };
pub const more_tag = "agent-picker.more";
pub const effort_tags = [_][]const u8{ "agent-picker.effort.0", "agent-picker.effort.1", "agent-picker.effort.2", "agent-picker.effort.3", "agent-picker.effort.4", "agent-picker.effort.5" };
pub const mode_tags = [_][]const u8{ "agent-picker.mode.0", "agent-picker.mode.1" };
pub const search_tag = "agent-picker.search";
/// "Plan first", the switch under the permission modes, and the line beside
/// the modes while every prompt is skipped.
pub const plan_first_tag = "agent-picker.option";
pub const skipped_tag = "agent-picker.alert";

/// The popover's size, in logical pixels.
pub const width: f32 = 560;
pub const max_height: f32 = 460;

/// What "Plan first" does, beside its switch.
pub const plan_first_text = "Nothing changes until you approve the agent's plan";
/// The same while Turbo mode runs: nobody is there to approve one.
pub const plan_first_turbo_text = "Waits while Turbo mode is on: nobody is there to approve a plan";

/// How many rows the list holds: the CLI's default, its models, the ones the person named
/// for their account, and a saved choice it no longer lists.
pub const max_rows = 2 + models_mod.max_models + account_mod.max_models;

/// The picker's own state, on the pane.
pub const State = struct {
    open: bool = false,
    /// Where it hangs from (window logical coordinates).
    anchor: dvui.Rect = .{},
    /// The provider the rail shows: the running one, or one not installed
    /// whose install words are up.
    shown: ?agent_api.Provider = null,
    /// An account that keeps its own conversations was picked: the list asks first.
    asked: ?account_choice.Pick = null,
    /// "All accounts" was picked: the list has them, and the search finds one.
    all_accounts: bool = false,
    search: [64]u8 = @splat(0),
    show_more: bool = false,
};

/// **Open or close the picker**, under `anchor` (window logical
/// coordinates), else under the title bar's agent caption, else at the top
/// of the chat column.
pub fn toggleAgentPicker(self: *ChatPane, anchor: ?dvui.Rect) void {
    if (self.picker.open) {
        self.picker.open = false;
        return;
    }
    if (self.mode != .live) return;
    self.picker = .{
        .open = true,
        .anchor = anchor orelse title_bar.pressable_caption orelse self.top_anchor,
        .shown = self.mode.live.provider,
    };
}

/// A level as the picker writes it.
pub fn effortLabel(level: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "none", "None" },     .{ "minimal", "Minimal" }, .{ "low", "Low" },
        .{ "medium", "Medium" }, .{ "high", "High" },       .{ "xhigh", "Extra high" },
        .{ "max", "Max" },       .{ "ultra", "Ultra" },
    };
    for (names) |pair| if (std.mem.eql(u8, pair[0], level)) return pair[1];
    return level;
}

/// Where the list came from, said under the CLI's name.
pub fn sourceLabel(source: models_mod.Source) []const u8 {
    return switch (source) {
        .none => "",
        .aliases => "short names, the full list once it starts",
        .bundled => "the list this version ships with",
        .live => "the models your account has",
        .session => "as the running CLI reports them",
    };
}

/// One row of the list, and what a pick of it chooses.
pub const Row = struct {
    label: []const u8,
    detail: []const u8 = "",
    /// The `--model` value; null is the CLI's own default.
    value: ?[]const u8,
    checked: bool = false,
    hidden: bool = false,
};

/// Where `rows` writes the names it makes: they live as long as this does.
pub const Names = [max_rows][model_names.max_len]u8;

/// **The list's rows**: the CLI's default first, then every model it
/// offers by its name ("Opus 5.6", `ModelList.nameOf`), then those the person named for
/// their account (`own`), then a saved choice it no longer lists (shown, never swapped).
pub fn rows(out: *[max_rows]Row, names: *Names, list: models_mod.ModelList, own: []const []const u8, choice: ?[]const u8) []Row {
    var count: usize = 0;
    // What "Default" chooses: the CLI's words for it, else its model's name;
    // a default called just "Default" (Claude Code's before a session) says
    // whose choice it is instead of its name twice.
    const own_choice = "The CLI's own choice";
    const default_detail = if (list.default) |entry|
        (if (entry.description.len > 0)
            entry.description
        else if (entry.display_name.len > 0 and !std.ascii.eqlIgnoreCase(entry.display_name, "default"))
            entry.display_name
        else
            own_choice)
    else
        own_choice;
    out[count] = .{ .label = "Default", .detail = default_detail, .value = null, .checked = choice == null };
    count += 1;
    var found = choice == null;
    for (list.models) |model| {
        if (count == out.len) break;
        const checked = if (choice) |picked| std.mem.eql(u8, picked, model.value) else false;
        found = found or checked;
        const label = models_mod.nameOfModel(&names[count], model);
        out[count] = .{
            .label = label,
            .detail = withoutName(model.description, label),
            .value = model.value,
            .checked = checked,
            .hidden = model.hidden,
        };
        count += 1;
    }
    for (own) |slug| {
        if (count == out.len) break;
        const listed = for (list.models) |model| {
            if (std.mem.eql(u8, model.value, slug)) break true;
        } else false;
        if (listed) continue;
        const checked = if (choice) |picked| std.mem.eql(u8, picked, slug) else false;
        found = found or checked;
        out[count] = .{ .label = slug, .detail = "One you named for this account", .value = slug, .checked = checked };
        count += 1;
    }
    if (!found and count < out.len) {
        out[count] = .{ .label = model_names.format(&names[count], choice.?), .detail = "Saved choice, not in the CLI's list", .value = choice, .checked = true };
        count += 1;
    }
    return out[0..count];
}

/// A model's line without the name its row already shows: "Opus 5.6 · For
/// complex work" is "For complex work" under "Opus 5.6".
fn withoutName(description: []const u8, name: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, description, name)) return description;
    const rest = description[name.len..];
    const separator = " · ";
    return if (std.mem.startsWith(u8, rest, separator)) rest[separator.len..] else description;
}

/// **The effort a model pick keeps**: the chosen one when the new model
/// takes it, else back to the CLI's own (`"default"`).
pub fn effortAfter(list: models_mod.ModelList, model: ?[]const u8, effort: ?[]const u8) []const u8 {
    const level = effort orelse return "default";
    if (list.models.len == 0 and list.default == null) return level;
    return if (list.takesEffort(model, level)) level else "default";
}

/// Draw the picker when it is open; every frame from `ChatPane.draw`.
pub fn drawAgentPicker(self: *ChatPane) void {
    if (!self.picker.open) return;
    if (self.mode != .live) {
        self.picker.open = false;
        return;
    }
    const agent = self.mode.live;
    const shown = self.picker.shown orelse agent.provider;
    const busy = self.isBusy();

    // The rail: every CLI the editor offers, and the person's accounts with each.
    var rail: picker_accounts.Rail = .{};
    const asked: ?*const account_choice.Pick = if (self.picker.asked) |*one| one else null;
    const frame_arena = dvui.currentWindow().arena();
    const everyone: ?picker_accounts.Everyone = if (asked == null and self.picker.all_accounts)
        picker_accounts.Everyone.find(agent, frame_arena, std.mem.sliceTo(&self.picker.search, 0)) catch null
    else
        null;
    rail.fill(agent, if (asked) |one| .{ .question = one } else if (everyone != null) .accounts else .{ .models = shown }, providerIcon);
    const found = agent.allDiscoveries()[@backingInt(shown)];
    const active = asked == null and everyone == null and shown == agent.provider and found.executable != null;

    // The header: its name, its version and where the list came from.
    var subtitle_buffer: [128]u8 = undefined;
    const list = if (active) agent.modelList() else models_mod.ModelList{};
    const source = sourceLabel(list.source);
    const subtitle: []const u8 = if (found.version) |version|
        (if (source.len > 0)
            std.fmt.bufPrint(&subtitle_buffer, "{s} · {s}", .{ version, source }) catch version
        else
            version)
    else
        source;
    var notice_buffer: [600]u8 = undefined;
    const other = discover.otherProgramText(found, &.{});
    const notice: []const u8 = if (asked) |one|
        (if (busy) "The account can change once this turn ends." else picker_accounts.question(agent, one, &notice_buffer))
    else if (everyone != null)
        ""
    else if (found.executable == null)
        std.fmt.bufPrint(&notice_buffer, "Not installed. {s}{s}{s} Once this turn ends, pick it here and a card sets it up.", .{ other, if (other.len > 0) " " else "", setup_offers.of(shown).price }) catch "Not installed."
    else if (!active)
        "Pick it to switch: the chat goes on with it from the next turn."
    else if (shown == .codex and list.source != .live)
        "This is the list your Codex version ships with; the models your account has show once a Codex turn has run. Update Codex for newer models."
    else if (busy)
        "A change applies once this turn ends."
    else
        "";

    // The models.
    var row_storage: [max_rows]Row = undefined;
    var name_storage: Names = undefined;
    var listed = if (active) rows(&row_storage, &name_storage, list, agent.accounts.modelsOf(shown), agent.model_choice) else row_storage[0..0];
    var yes_buffer: [256]u8 = undefined;
    if (asked) |one| if (!busy) {
        row_storage[0] = .{ .label = std.fmt.bufPrint(&yes_buffer, "Go on with {s}", .{picker_accounts.nameOfPick(agent, one)}) catch "Go on with it", .detail = "In its own conversation of this project, or a new one", .value = null };
        listed = row_storage[0..1];
    };
    var models: [max_rows]ds.chat.AgentPicker.Model = undefined;
    for (listed, 0..) |row, index| models[index] = .{
        .label = row.label,
        .detail = row.detail,
        .checked = row.checked,
        .hidden = row.hidden,
        // On hover, exactly what `--model` is given.
        .tooltip = if (row.value) |slug| std.fmt.allocPrint(frame_arena, "{s}{s}{s}", .{ slug, if (row.detail.len > 0) "\n" else "", row.detail }) catch row.detail else row.detail,
    };

    // The efforts the chosen model takes, after "Default".
    var effort_storage: [models_mod.max_efforts][]const u8 = undefined;
    const levels = if (active) list.effortsFor(agent.model_choice, &effort_storage) else effort_storage[0..0];
    var efforts: [1 + models_mod.max_efforts]ds.chat.AgentPicker.Effort = undefined;
    var effort_count: usize = 0;
    if (levels.len > 0) {
        efforts[0] = .{ .label = "Default", .checked = agent.effort_choice == null };
        effort_count = 1;
        for (levels) |level| {
            efforts[effort_count] = .{ .label = effortLabel(level), .checked = if (agent.effort_choice) |chosen| std.mem.eql(u8, chosen, level) else false };
            effort_count += 1;
        }
    }
    const effort_caption: []const u8 = for (listed) |row| {
        if (row.checked) break row.label;
    } else "";

    const bypass = agent.bypassOn();
    const modes = [_]ds.chat.AgentPicker.Mode{
        .{ .label = "Ask first", .checked = !bypass },
        .{ .label = "Skip prompts", .checked = bypass, .danger = true },
    };

    var title_buffer: [256]u8 = undefined;
    const action = ds.chat.agentPicker(@src())
        .anchor(.cast(self.picker.anchor))
        .width(width)
        .maxHeight(max_height)
        .providers(rail.list(), rail.selected)
        .title(if (asked) |one| picker_accounts.nameOfPick(agent, one) else if (everyone != null) picker_accounts.all_accounts else agent.accounts.titleOf(shown, agent_mod.capabilitiesOf(shown).display_name, &title_buffer))
        .subtitle(if (asked == null and everyone == null) subtitle else "")
        .notice(notice)
        .search(&self.picker.search)
        .models(if (everyone) |list_of| list_of.rows else models[0..listed.len], &self.picker.show_more)
        .listOf(if (everyone != null) .{ .search = "Search accounts…", .nothing = "No account matches", .searched = true } else .{})
        .efforts(efforts[0..effort_count], effort_caption)
        .modes(&modes, "Applies from the next turn")
        .alert(if (bypass) permissions_skipped.picker_text else "")
        .option(if (active and agent.capabilities().plan_turns) .{
            .label = chat_composer.plan_first_label,
            .detail = if (agent.turboMode() != null) plan_first_turbo_text else plan_first_text,
            .on = self.plan_first,
        } else null)
        .draw();

    switch (action) {
        .none => {},
        .close => self.picker.open = false,
        .provider => |index| if (rail.all_at == index) showAllAccounts(self) else pickEntry(self, agent, rail.entries[index], busy),
        .model => |index| if (asked) |one|
            takeAccount(self, one.*)
        else if (everyone) |list_of|
            pickEntry(self, agent, list_of.entries[index], busy)
        else if (index < listed.len) pickModelRow(self, agent, list, listed[index]),
        .effort => |index| if (index < effort_count) pickEffort(self, agent, if (index == 0) null else levels[index - 1]),
        .mode => |index| {
            if (index == 0) {
                if (bypass) chat_commands.turnOffBypass(self);
            } else if (!bypass) {
                // Skipping every prompt is confirmed where it always is,
                // with its warning (docs/PRIVACY.md).
                self.sheet_request = .{ .which = .permissions };
                self.picker.open = false;
            }
        },
        .option => self.queue(.toggle_plan_first),
    }
}

/// A button of the rail. The account in use of its agent goes the way of the agent; another
/// is taken up, after a question where the conversation would not go with it.
fn pickEntry(self: *ChatPane, agent: *AgentSession, entry: picker_accounts.Entry, busy: bool) void {
    self.picker.asked = null;
    self.picker.all_accounts = false;
    if (entry.in_use) return pickProvider(self, agent, entry.provider, busy);
    self.picker.shown = entry.provider;
    self.picker.show_more = false;
    @memset(&self.picker.search, 0);
    const pick: account_choice.Pick = .init(entry.provider, entry.id);
    if (busy or picker_accounts.asksFirst(agent, dvui.currentWindow().arena(), &pick)) {
        self.picker.asked = pick;
        return;
    }
    takeAccount(self, pick);
}

fn showAllAccounts(self: *ChatPane) void {
    self.picker.asked = null;
    self.picker.all_accounts = true;
    @memset(&self.picker.search, 0);
}

fn takeAccount(self: *ChatPane, pick: account_choice.Pick) void {
    self.picker.asked = null;
    self.picker.open = false;
    self.queue(.{ .agent_setup = .{ .use_account = pick } });
}

fn pickProvider(self: *ChatPane, agent: *AgentSession, provider: agent_api.Provider, busy: bool) void {
    self.picker.shown = provider;
    self.picker.show_more = false;
    @memset(&self.picker.search, 0);
    const installed = agent.allDiscoveries()[@backingInt(provider)].executable != null;
    if (busy) return;
    // The card in the chat gets it: what it costs, Install, Sign in.
    if (!installed) {
        self.picker.open = false;
        return self.queue(.{ .agent_setup = .{ .pick = provider } });
    }
    if (provider != agent.provider) self.queue(.{ .switch_provider = provider });
}

fn pickModelRow(self: *ChatPane, agent: *AgentSession, list: models_mod.ModelList, row: Row) void {
    if (row.checked) return;
    const effort = effortAfter(list, row.value, agent.effort_choice);
    self.queue(.{ .agent_choice = .init(row.value orelse "default", effort, row.label) });
}

fn pickEffort(self: *ChatPane, agent: *AgentSession, level: ?[]const u8) void {
    const same = if (level) |word| (if (agent.effort_choice) |chosen| std.mem.eql(u8, chosen, word) else false) else agent.effort_choice == null;
    if (same) return;
    self.queue(.{ .agent_choice = .init(null, level orelse "default", if (level) |word| effortLabel(word) else "") });
}

/// **A pick, carried to the end of the frame** (a followup): the model and
/// the effort as `set_agent_model` takes them — null keeps, `"default"`
/// clears — and what the chat line calls it. Copied, because the list it
/// came from may be replaced before the frame ends.
pub const Choice = struct {
    model: Text = .{},
    effort: Text = .{},
    label: Text = .{},

    pub const Text = struct {
        set: bool = false,
        bytes: [96]u8 = undefined,
        len: u8 = 0,

        fn of(value: ?[]const u8) Text {
            const text = value orelse return .{};
            var out: Text = .{ .set = true };
            const length = @min(text.len, out.bytes.len);
            @memcpy(out.bytes[0..length], text[0..length]);
            out.len = @intCast(length);
            return out;
        }

        pub fn get(self: *const Text) ?[]const u8 {
            return if (self.set) self.bytes[0..self.len] else null;
        }
    };

    pub fn init(model: ?[]const u8, effort: ?[]const u8, label: []const u8) Choice {
        return .{ .model = .of(model), .effort = .of(effort), .label = .of(label) };
    }
};

/// **Apply a pick** through the one op every door shares
/// (`set_agent_model`). The session restarts the CLI on its own
/// conversation once it is idle (`AgentSession.followChoice`), so nothing
/// is cut off mid-turn and no turn is spent.
pub fn apply(self: *ChatPane, agent: *AgentSession, choice: Choice) !void {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    agent.nameAccount();
    _ = self.session.ops().setAgentModel(arena_state.allocator(), .{
        .provider = @tagName(agent.provider),
        .model = choice.model.get(),
        .effort = choice.effort.get(),
    }) catch |err| {
        log.warn("model choice not saved: {s}", .{@errorName(err)});
        try self.convo.appendSystemFmt("The choice was not saved ({s}).", .{@errorName(err)});
        return;
    };
    // Now, not at the next pump: the picker's check mark moves this frame,
    // and an idle CLI is restarted on its conversation at once.
    const busy = self.isBusy();
    if (agent.followChoice(busy)) self.announced = false;
    const when: []const u8 = if (busy) "once this turn ends" else "from the next turn";
    const label = choice.label.get() orelse "";
    if (choice.model.get() != null) {
        try self.convo.appendSystemFmt("Model: {s} — {s}, on the same conversation.", .{ label, when });
    } else {
        try self.convo.appendSystemFmt("Reasoning effort: {s} — {s}.", .{ if (label.len > 0) label else "the CLI's own", when });
    }
}

fn providerIcon(provider: agent_api.Provider) ds.Source {
    return switch (provider) {
        .claude => ds.Source.namedIcon("claude", ds.icons.sparkles),
        .codex => ds.Source.namedIcon("codex", ds.icons.terminal),
        .gemini => ds.Source.namedIcon("gemini", ds.icons.star),
        .antigravity => ds.Source.namedIcon("antigravity", ds.icons.orbit),
    };
}
