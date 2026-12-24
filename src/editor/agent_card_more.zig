//! **What folds open under the setup card's one button** (`agent_card.zig`): the other ways
//! to sign in, and the person's own set-up (their program, folder, variables). And what a
//! sign-in that runs shows besides its page: a code to type there, the same in a terminal.
//!
//! The card holds one `More`. Its clicks come back with the card's own, and are applied
//! after the frame (`apply`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const account_choice = @import("account_choice.zig");
const account_form = @import("account_form.zig");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const agent_api = @import("../agent/api.zig");
const agent_card = @import("agent_card.zig");
const agent_session = @import("agent_session.zig");
const chat_pane = @import("chat_pane.zig");
const console_card = @import("../agent/console_process.zig");
const launch = @import("../agent/launch.zig");
const layout = @import("layout.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const sign_in_ways = @import("sign_in_ways.zig");
const ways = @import("../agent/ways.zig");

const AgentCard = agent_card.AgentCard;
const AgentSession = agent_session.AgentSession;
const Allocator = std.mem.Allocator;
const ChatPane = chat_pane.ChatPane;
const Provider = agent_api.Provider;
const log = @import("../util/log.zig").scoped(.chat);

/// "Other ways to sign in" and "I have my own set-up".
pub const ways_tag = "agent-card-ways";
pub const set_up_tag = "agent-card-set-up";
/// Under the ways: for whoever signed in in a terminal.
pub const look_tag = "agent-card-ways-look";

pub const What = union(enum) {
    /// Fold them open, or in again.
    ways,
    set_up,
    way: *const ways.Way,
    /// The form's two buttons.
    save,
    cancel,
    /// The sign-in that runs, once more from its beginning.
    again,
    copy_code,
    copy_terminal,
    look_again,
};

/// A click, about `provider`.
pub const Click = struct { provider: Provider, what: What };

pub const More = struct {
    unfolded: enum { nothing, ways, form } = .nothing,
    form: ?*account_form.Form = null,
    ask: ?*sign_in_ways.Ask = null,
    /// The way whose key the card's field takes.
    key_way: ?*const ways.Way = null,
    /// What the shown program is started with.
    set_up: ?*launch.SetUp = null,
    /// The sign-in that runs or ran last, and whether a key went with it.
    args: []const []const u8 = &.{},
    keyed: bool = false,
    /// Why it ended without an account, when its program said so; static.
    why: []const u8 = "",
    /// The account's name, where the agent has more than one.
    name: [4 * account_mod.max_name]u8 = undefined,
    name_len: usize = 0,
    /// `accounts.signInCount()` when the agent was last asked.
    seen_sign_ins: ?u32 = null,

    /// Fold it in: what was typed goes.
    pub fn close(self: *More) void {
        if (self.form) |form| form.destroy();
        self.form = null;
        if (self.ask) |ask| ask.destroy();
        self.ask = null;
        self.unfolded = .nothing;
    }

    pub fn deinit(self: *More) void {
        self.close();
        self.hold(null);
    }

    fn hold(self: *More, set_up: ?*launch.SetUp) void {
        const next = if (set_up) |one| one.retain() else null;
        if (self.set_up) |old| old.release();
        self.set_up = next;
    }

    /// A sign-in starts with these.
    pub fn begun(self: *More, set_up: ?*launch.SetUp, args: []const []const u8, keyed: bool) void {
        self.hold(set_up);
        self.args = args;
        self.keyed = keyed;
        self.why = "";
    }

    /// It ended: keep what its program said about it.
    pub fn ended(self: *More, provider: Provider, process: *console_card.ConsoleProcess) void {
        self.why = sign_in_ways.whyNot(process, provider);
    }

    /// Once a frame, for the card's title.
    pub fn noteName(self: *More, name: []const u8) void {
        self.name_len = @min(name.len, self.name.len);
        @memcpy(self.name[0..self.name_len], name[0..self.name_len]);
    }

    /// Whether an account was signed in or out elsewhere (Settings) since this was last asked.
    pub fn signInsMoved(self: *More) bool {
        const now = accounts.signInCount();
        defer self.seen_sign_ins = now;
        return self.seen_sign_ins != null and self.seen_sign_ins.? != now;
    }

    /// "Sign in to Codex", and which account where there is more than one.
    pub fn title(self: *const More, buffer: []u8, provider: Provider) []const u8 {
        const agent = setup_offers.of(provider).name;
        const name = self.name[0..self.name_len];
        if (name.len == 0 or std.mem.eql(u8, name, agent)) return std.fmt.bufPrint(buffer, "Sign in to {s}", .{agent}) catch "Sign in";
        return std.fmt.bufPrint(buffer, "Sign in to {s}: {s}", .{ agent, name }) catch "Sign in";
    }

    fn unfoldForm(self: *More, allocator: Allocator, base: account_mod.Account, besides: []const u8) Allocator.Error!void {
        const form = try account_form.Form.create(allocator, base, besides);
        self.close();
        self.form = form;
        self.unfolded = .form;
    }

    // ── Drawing ──

    /// The two that fold open, each with what is in it. `signs_in`: the program is there, so
    /// it can be asked for its other ways.
    pub fn draw(self: *More, provider: Provider, signs_in: bool) ?Click {
        const ink: account_form.Ink = .card();
        const theme = ds.tokens.current;
        var what: ?What = null;
        // Lines that belong together: none of them is the card's own row of buttons.
        var group = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer group.deinit();
        if (signs_in) {
            if (layout.foldButton(@src(), "Other ways to sign in", self.unfolded == .ways).tag(ways_tag).draw()) what = .ways;
            if (self.unfolded == .ways) {
                const help = if (self.ask) |ask| ask.answer() else "";
                if (help == null) dvui.refresh(null, @src(), null);
                if (sign_in_ways.drawList(provider, help, ink)) |way| what = .{ .way = way };
                if (sign_in_ways.drawTerminal(provider, self.set_up, ways.plainSignIn(provider), ink) != null) what = .copy_terminal;
                if (layout.lineButton(@src(), "Look again").tag(look_tag).draw()) what = .look_again;
            }
        }
        if (layout.foldButton(@src(), "I have my own set-up", self.unfolded == .form).tag(set_up_tag).draw()) what = .set_up;
        if (self.unfolded == .form) if (self.form) |form| switch (form.draw(ink)) {
            .none => {},
            .save => what = .save,
            .cancel => what = .cancel,
        };
        return if (what) |clicked| .{ .provider = provider, .what = clicked } else null;
    }

    /// The code to type on the maker's page, while there is one.
    pub fn drawCode(self: *const More, provider: Provider, process: *console_card.ConsoleProcess) ?Click {
        _ = self;
        var buffer: [ways.max_code_len]u8 = undefined;
        const code = process.codeText(&buffer);
        if (code.len == 0 or !sign_in_ways.drawCode(code, .card())) return null;
        return .{ .provider = provider, .what = .copy_code };
    }

    /// The sign-in that runs, as a person would type it.
    pub fn drawTerminal(self: *const More, provider: Provider) ?Click {
        if (sign_in_ways.drawTerminal(provider, self.set_up, self.args, .card()) == null) return null;
        return .{ .provider = provider, .what = .copy_terminal };
    }
};

/// Whether `process` waits for a code to be typed on a page: then it takes none here.
pub fn showsCode(process: *console_card.ConsoleProcess) bool {
    var buffer: [ways.max_code_len]u8 = undefined;
    return process.codeText(&buffer).len > 0;
}

/// Do what `click` asked for, after the frame.
pub fn apply(card: *AgentCard, pane: *ChatPane, agent: *AgentSession, click: Click) !void {
    const more = &card.more;
    const provider = click.provider;
    switch (click.what) {
        .ways => {
            const was_open = more.unfolded == .ways;
            more.close();
            if (was_open) return;
            // From a sign-in that failed back to the choice of how.
            if (card.trouble != null) {
                card.trouble = null;
                card.picked = provider;
            }
            more.hold(agent.accounts.of(provider));
            more.unfolded = .ways;
            const executable = pane.providerExecutable(agent, provider) orelse return;
            more.ask = sign_in_ways.Ask.start(pane.allocator, provider, executable, more.set_up) catch |err| {
                log.warn("could not ask what the sign-in takes: {s}", .{@errorName(err)});
                return;
            };
        },
        .set_up => {
            const was_open = more.unfolded == .form;
            more.close();
            if (!was_open) try more.unfoldForm(pane.allocator, .{ .agent = provider }, "");
        },
        .way => |way| switch (way.how) {
            .browser, .device => |args| card.startSignIn(pane, agent, provider, args, null),
            .key => {
                more.close();
                more.key_way = way;
                card.picked = provider;
                card.keying = true;
            },
            .account => |form| try more.unfoldForm(pane.allocator, .{
                .agent = provider,
                .name = way.name,
                .variables = form.variables,
                .arguments = form.arguments,
            }, form.besides),
            .outside => {},
        },
        .save => {
            const form = more.form orelse return;
            const id = form.save(agent.accounts.place) orelse return;
            defer pane.allocator.free(id);
            more.close();
            if (pane.isBusy()) return pane.convo.appendSystem("The account is added. Pick it beside the model once this turn ends.");
            const chosen: account_choice.Pick = .init(provider, id);
            try account_choice.use(pane, agent, &chosen);
        },
        .cancel => more.close(),
        .again => if (more.keyed) {
            card.endSignIn();
            card.picked = provider;
            card.keying = true;
        } else card.startSignIn(pane, agent, provider, more.args, null),
        .copy_code => {
            const process = card.sign_in orelse return;
            var buffer: [ways.max_code_len]u8 = undefined;
            agent_card.goTo(pane, process.codeText(&buffer), true);
        },
        .copy_terminal => {
            var arena_state: std.heap.ArenaAllocator = .init(pane.allocator);
            defer arena_state.deinit();
            const args = if (card.sign_in != null) more.args else ways.plainSignIn(provider);
            agent_card.goTo(pane, try ways.terminalCommand(arena_state.allocator(), provider, more.set_up, args), true);
        },
        .look_again => card.lookAgain(pane, agent),
    }
}

test {
    _ = @import("agent_card_more_tests.zig");
}
