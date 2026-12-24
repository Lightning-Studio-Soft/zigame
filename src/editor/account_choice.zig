//! **Which of the person's accounts an agent uses in this project**: the question the setup
//! card asks when the chosen one can't be used, the list to choose from, and what a click
//! on one of them does (`AgentSession.switchAccount`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const accounts = @import("../agent/accounts.zig");
const agent_api = @import("../agent/api.zig");
const agent_session = @import("agent_session.zig");
const layout = @import("layout.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const session_accounts = @import("session_accounts.zig");
const chat_pane = @import("chat_pane.zig");
const SessionAccounts = session_accounts.SessionAccounts;

const AgentSession = agent_session.AgentSession;
const ChatPane = chat_pane.ChatPane;
const Provider = agent_api.Provider;

/// The buttons of the list, in its order; one after them has none.
pub const account_tags = [_][]const u8{ "account-choice-0", "account-choice-1", "account-choice-2", "account-choice-3", "account-choice-4", "account-choice-5" };

/// The search over a long list, and its clear button.
pub const search_tag = "account-choice-search";
pub const search_clear_tag = "account-choice-search-clear";

/// One account, chosen: its own copy of the id, for the click outlives the list.
pub const Pick = struct {
    provider: Provider,
    bytes: [32]u8 = undefined,
    len: u8 = 0,

    pub fn init(provider: Provider, chosen: []const u8) Pick {
        var out: Pick = .{ .provider = provider };
        const len = @min(chosen.len, out.bytes.len);
        @memcpy(out.bytes[0..len], chosen[0..len]);
        out.len = @intCast(len);
        return out;
    }

    pub fn id(self: *const Pick) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The chosen account can't be used: which one then? Its strings are the session's.
pub const Question = struct {
    provider: Provider,
    why: []const u8,
    from: *const SessionAccounts,

    /// Null while nothing is to be asked.
    pub fn of(agent: *const AgentSession) ?Question {
        return .{ .provider = agent.provider, .why = agent.accountStopped() orelse return null, .from = &agent.accounts };
    }

    /// The accounts that can be used in its place, in `arena`.
    fn answers(self: Question, arena: std.mem.Allocator) std.mem.Allocator.Error![]const session_accounts.Offer {
        var out: std.ArrayList(session_accounts.Offer) = .empty;
        // What the person has only not said yes to is the likely answer.
        const stopped = if (self.from.canStillBeChosen(self.provider)) "" else self.from.idOf(self.provider) orelse @tagName(self.provider);
        var index: usize = 0;
        while (self.from.offerAt(self.provider, index)) |offer| : (index += 1) {
            if (!std.mem.eql(u8, offer.id, stopped)) try out.append(arena, offer);
        }
        return out.items;
    }
};

/// A button for every account that can be used, and a search over more than a person reads
/// at a glance. None is the first choice: each costs somebody else. Answers the click.
pub fn drawList(question: Question) ?Pick {
    const all = question.answers(dvui.currentWindow().arena()) catch return null;
    var click: ?Pick = null;
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = ds.tokens.current.space_sm }, .{ .expand = .horizontal });
    defer list.deinit();
    const search = searchOf(list.data().id) orelse return null;
    // Esc clears the words before it ends anything else in the chat.
    if (search.focused and search.text().len > 0 and search_field.takeEscape()) _ = search.clear();
    search.draw(@src(), all.len, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search accounts" });
    var left = list_find.order(search.text(), session_accounts.Offer, all, entryOf);
    const taken = search.settle(left.count());
    var position: usize = 0;
    while (left.next()) |index| : (position += 1) {
        var strip = dvui.box(@src(), .{}, .{ .id_extra = index, .expand = .horizontal });
        defer strip.deinit();
        search.mark(position, strip.data());
        var button = layout.button(@src(), all[index].name, .outlined).idExtra(index).expand(.horizontal);
        if (position < account_tags.len) button = button.tag(account_tags[position]);
        if (button.draw() or taken == position) click = .init(question.provider, all[index].id);
    }
    if (position == 0 and all.len > 0) search_field.nothing(@src(), "account", search.text());
    return click;
}

/// The words live as long as the list is drawn. It does not ask for the keyboard: the card
/// came by itself, and the person may be typing.
fn searchOf(list: dvui.Id) ?*search_field.Search {
    const name = "_zg_account_search";
    return dvui.dataGetPtr(null, list, name, search_field.Search) orelse {
        dvui.dataSet(null, list, name, search_field.Search{ .opening = false });
        return dvui.dataGetPtr(null, list, name, search_field.Search);
    };
}

fn entryOf(offer: *const session_accounts.Offer) list_find.Entry {
    return .{ .name = offer.name };
}

/// **Use the picked account from here on.** Not while the agent works. The setup card looks
/// at it and starts it, or says what it needs.
pub fn use(pane: *ChatPane, agent: *AgentSession, pick: *const Pick) !void {
    if (pane.isBusy()) return;
    const turbo_was_on = agent.turboMode() != null;
    const moved = agent.switchAccount(pick.provider, pick.id()) catch |err| {
        const condition: accounts.Condition = if (agent.accounts.book) |*book| book.condition else .fine;
        return pane.convo.appendSystemFmt("The account was not changed. {s}", .{accounts.sentenceOf(err, condition)});
    };
    if (moved == .nothing) return;
    pane.agent_card.forget();
    pane.agentChanged(agent, turbo_was_on);
    pane.auth_error = false;
    pane.setup_open = false;
    const name = agent.accounts.nameOf(pick.provider);
    const shown = if (name.len > 0) name else agent.capabilities().display_name;
    try pane.convo.appendSystemFmt("Using {s}. {s}", .{ shown, switch (moved) {
        .same_conversation => "It has the same config folder, so your conversation goes on.",
        else => "Each account keeps its own conversation; all of them work on this project.",
    } });
}
