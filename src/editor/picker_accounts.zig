//! **The person's accounts in the agent picker** (`chat_model_picker.zig`): where an agent
//! has more than one, its rail has a button for each, and picking one that keeps its own
//! conversations says so and waits for a yes. A rail that would be longer than a person
//! reads at a glance ends in "All accounts": every one there is, with a search.
const std = @import("std");
const ds = @import("dvui_ds");
const account_choice = @import("account_choice.zig");
const agent_api = @import("../agent/api.zig");
const agent_mod = @import("../agent/agent.zig");
const agent_session = @import("agent_session.zig");
const list_find = @import("list_find.zig");
const session_accounts = @import("session_accounts.zig");

const AgentSession = agent_session.AgentSession;
const Picker = ds.chat.AgentPicker;
const Provider = agent_api.Provider;

/// Buttons of the rail. With more accounts than that the last one is "All accounts".
pub const max_buttons = list_find.most_without;
pub const all_accounts = "All accounts";

/// One account to pick: a button of the rail, a row of "All accounts".
pub const Entry = struct {
    provider: Provider,
    /// The account's, or the agent's bare name. The session's string, as `name` is.
    id: []const u8,
    name: []const u8,
    /// This one, of its agent's, is used in the project.
    in_use: bool,
};

pub const Rail = struct {
    buttons: [max_buttons]Picker.Provider = undefined,
    entries: [max_buttons]Entry = undefined,
    names: [max_buttons][256]u8 = undefined,
    count: usize = 0,
    /// The button the list is of; `none` when it has none.
    selected: usize = none,
    /// "All accounts", when there are more than buttons.
    all_at: ?usize = null,

    const none = std.math.maxInt(usize);

    /// What the picker's list is of.
    pub const Up = union(enum) {
        /// The models of this agent's account in use.
        models: Provider,
        /// A question about this account.
        question: *const account_choice.Pick,
        /// Every account.
        accounts,
    };

    /// Every agent the editor offers, each account of one that has several.
    pub fn fill(self: *Rail, agent: *const AgentSession, up: Up, icon: *const fn (Provider) ds.Source) void {
        self.count = 0;
        self.selected = none;
        self.all_at = null;
        const all = countAll(agent);
        const room = if (list_find.needed(all)) max_buttons - 1 else max_buttons;
        for (agent_api.offered_providers) |provider| {
            const name = agent_mod.capabilitiesOf(provider).display_name;
            const several = agent.accounts.offerAt(provider, 1) != null;
            // The last one left stands for its agent, though the project had another.
            const named_at: ?usize = if (several) usedAt(agent, provider) else 0;
            var index: usize = 0;
            while (agent.accounts.offerAt(provider, index)) |offer| : (index += 1) {
                const is_named = named_at == index;
                // Room is kept for the one in use, and for every agent after this one.
                const kept = agentsAfter(provider) + @intFromBool(named_at != null and named_at.? > index);
                if (!is_named and self.count + 1 + kept > room) continue;
                const in_use = isInUse(agent, provider, offer.id);
                const usual = index == 0;
                self.buttons[self.count] = .{
                    .name = name,
                    // An account beside the usual one shows its first letter.
                    .icon = if (usual) icon(provider) else null,
                    // One that is not in use is looked at when it is picked.
                    .installed = !in_use or agent.allDiscoveries()[@backingInt(provider)].executable != null,
                };
                if (several and !std.mem.eql(u8, offer.name, name)) self.buttons[self.count].name = letterFirst(&self.names[self.count], offer.name, name);
                self.entries[self.count] = .{ .provider = provider, .id = offer.id, .name = offer.name, .in_use = in_use };
                const is_up = switch (up) {
                    .models => |shown| provider == shown and is_named,
                    .question => |one| one.provider == provider and std.mem.eql(u8, one.id(), offer.id),
                    .accounts => false,
                };
                if (is_up) self.selected = self.count;
                self.count += 1;
            }
        }
        if (all <= self.count) return;
        self.buttons[self.count] = .{ .name = all_accounts, .icon = ds.Source.namedIcon("ellipsis", ds.icons.ellipsis) };
        self.all_at = self.count;
        // A question about one without a button came from there.
        if (up == .accounts or (up == .question and self.selected == none)) self.selected = self.count;
        self.count += 1;
    }

    pub fn list(self: *const Rail) []const Picker.Provider {
        return self.buttons[0..self.count];
    }
};

/// **Every account there is**, what `query` leaves of them, best first.
pub const Everyone = struct {
    entries: []const Entry,
    rows: []const Picker.Model,

    pub fn find(agent: *const AgentSession, arena: std.mem.Allocator, query: []const u8) std.mem.Allocator.Error!Everyone {
        const all = try arena.alloc(Entry, countAll(agent));
        var count: usize = 0;
        for (agent_api.offered_providers) |provider| {
            var index: usize = 0;
            while (agent.accounts.offerAt(provider, index)) |offer| : (index += 1) {
                all[count] = .{ .provider = provider, .id = offer.id, .name = offer.name, .in_use = isInUse(agent, provider, offer.id) };
                count += 1;
            }
        }
        var left = list_find.order(query, Entry, all, searched);
        const entries = try arena.alloc(Entry, left.count());
        const rows = try arena.alloc(Picker.Model, entries.len);
        for (entries, rows) |*entry, *row| {
            entry.* = all[left.next().?];
            const agent_name = agent_mod.capabilitiesOf(entry.provider).display_name;
            row.* = .{
                .label = entry.name,
                .detail = if (std.mem.eql(u8, entry.name, agent_name)) "" else agent_name,
                .checked = entry.in_use and entry.provider == agent.provider,
            };
        }
        return .{ .entries = entries, .rows = rows };
    }

    fn searched(entry: *const Entry) list_find.Entry {
        return .{ .name = entry.name, .group = agent_mod.capabilitiesOf(entry.provider).display_name };
    }
};

/// How many accounts there are to pick, the agents without one of their own among them.
pub fn countAll(agent: *const AgentSession) usize {
    var count: usize = 0;
    for (agent_api.offered_providers) |provider| {
        var index: usize = 0;
        while (agent.accounts.offerAt(provider, index) != null) index += 1;
        count += index;
    }
    return count;
}

/// Where among `provider`'s accounts the project's is; null when it is lost.
fn usedAt(agent: *const AgentSession, provider: Provider) ?usize {
    const used = agent.accounts.idOf(provider) orelse @tagName(provider);
    var index: usize = 0;
    while (agent.accounts.offerAt(provider, index)) |offer| : (index += 1) if (std.mem.eql(u8, offer.id, used)) return index;
    return null;
}

/// Whether the project uses `id`. One that only its files name waits for the person's yes:
/// a click.
fn isInUse(agent: *const AgentSession, provider: Provider, id: []const u8) bool {
    return std.mem.eql(u8, id, agent.accounts.idOf(provider) orelse @tagName(provider)) and !agent.accounts.canStillBeChosen(provider);
}

/// "Work, Claude Code": the rail draws the first letter of a button without a picture.
fn letterFirst(buffer: []u8, name: []const u8, agent_name: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}, {s}", .{ name, agent_name }) catch name;
}

fn agentsAfter(provider: Provider) usize {
    const at = std.mem.indexOfScalar(Provider, &agent_api.offered_providers, provider) orelse return 0;
    return agent_api.offered_providers.len - 1 - at;
}

/// Whether taking the account up ends the chat's conversation here: it works in a folder of
/// its own, where its own conversations are. Not while nothing was said yet.
pub fn asksFirst(agent: *const AgentSession, arena: std.mem.Allocator, pick: *const account_choice.Pick) bool {
    if (!agent.hasConversation()) return false;
    const now = agent.accounts.folderOf(arena, agent.provider) catch return true;
    const its = agent.accounts.folderOfId(arena, pick.provider, pick.id()) catch return true;
    return pick.provider != agent.provider or !session_accounts.sameFolder(now, its);
}

/// The question's words. `buffer` holds them.
pub fn question(agent: *const AgentSession, pick: *const account_choice.Pick, buffer: []u8) []const u8 {
    const too_long = "That account keeps its own conversations. This one stays with the account it has.";
    const its = nameOfPick(agent, pick);
    if (agent.accounts.isLost(agent.provider)) return std.fmt.bufPrint(buffer, "{s} keeps its own conversations. This one stays with the account it had, which can't be used now.", .{its}) catch too_long;
    var now_buffer: [256]u8 = undefined;
    const now = agent.accounts.titleOf(agent.provider, agent.capabilities().display_name, &now_buffer);
    return std.fmt.bufPrint(buffer, "{s} keeps its own conversations. This one stays with {s}, and is here again when you pick that.", .{ its, now }) catch too_long;
}

/// The name of the account `pick` stands for; its agent's when it is gone.
pub fn nameOfPick(agent: *const AgentSession, pick: *const account_choice.Pick) []const u8 {
    var index: usize = 0;
    while (agent.accounts.offerAt(pick.provider, index)) |offer| : (index += 1) if (std.mem.eql(u8, offer.id, pick.id())) return offer.name;
    return agent_mod.capabilitiesOf(pick.provider).display_name;
}

test {
    _ = @import("picker_accounts_tests.zig");
}
