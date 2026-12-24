//! **The setup card**: from no coding agent to one that answers, a step at a time and
//! without leaving the editor. Which account do you have → one recommendation with its
//! price → Install, with progress and Cancel → Sign in, which notices by itself → gone.
//!
//! What comes next is `agent/setup.zig`'s to say, what a maker offers
//! `agent/setup_offers.zig`'s, and every trouble's sentence and button
//! `agent/setup_trouble.zig`'s: `zigame agent-setup` prints the same. The card holds
//! what runs meanwhile (a look at the computer, an installer, a sign-in), each off the
//! frame; `pump` asks them once a frame and draws nothing, `draw` draws and changes
//! nothing: a click is queued and applied after the frame (`apply`).
//!
//! Nothing here starts by itself but the look, which asks nothing of the network: an
//! install, a sign-in and a page each wait for their own click.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_api = @import("../agent/api.zig");
const agent_mod = @import("../agent/agent.zig");
const agent_sign_in = @import("agent_sign_in.zig");
const chat_pane = @import("chat_pane.zig");
const console_card = @import("../agent/console_process.zig");
const discover = @import("../agent/discover.zig");
const layout = @import("layout.zig");
const maker_install = @import("../agent/maker_install.zig");
const motion = @import("motion.zig");
const setup = @import("../agent/setup.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const theme_dvui = @import("theme_dvui.zig");
const account_choice = @import("account_choice.zig");
const agent_card_more = @import("agent_card_more.zig");
const agent_session = @import("agent_session.zig");
const AgentSession = agent_session.AgentSession;
const ChatPane = chat_pane.ChatPane;
const LinkRecorder = chat_pane.LinkRecorder;

const log = @import("../util/log.zig").scoped(.chat);

const Provider = agent_api.Provider;
const Account = setup_offers.Account;
const Trouble = setup_trouble.Trouble;

/// The card, its first button, and the rest of what a test (and the tour) looks for.
pub const card_tag = "agent-card";
pub const primary_tag = "agent-card-primary";
pub const other_tag = "agent-card-other";
pub const later_tag = "agent-card-later";
pub const cancel_tag = "agent-card-cancel";
pub const details_tag = "agent-card-details";
pub const page_tag = "agent-card-page";
pub const back_tag = "agent-card-back";
pub const again_tag = "agent-card-again";
pub const command_tag = "agent-card-command";
pub const copy_command_tag = "agent-card-copy-command";
pub const link_tag = "agent-card-link";
pub const open_link_tag = "agent-card-open-link";
pub const copy_link_tag = "agent-card-copy-link";
pub const code_tag = "agent-card-code";
pub const send_code_tag = "agent-card-send-code";
pub const key_tag = "agent-card-key";
pub const send_key_tag = "agent-card-send-key";
/// The button for each answer to the card's question, and for each agent by name.
pub const account_tags = tagsOf(Account, "agent-card-account-");
pub const agent_tags = tagsOf(Provider, "agent-card-agent-");
/// The quiet line over an empty chat, and its button for the other agent that works.
pub const ready_tag = "agent-ready";
pub const use_other_tag = "agent-ready-other";

fn tagsOf(comptime Named: type, comptime prefix: []const u8) [std.enums.values(Named).len][]const u8 {
    var out: [std.enums.values(Named).len][]const u8 = undefined;
    for (std.enums.values(Named), &out) |value, *tag| tag.* = prefix ++ @tagName(value);
    return out;
}

/// Which step the card is at.
pub const Stage = union(enum) {
    /// zigame looks for what is there.
    looking,
    /// Which of these accounts do you have?
    choose,
    /// Every agent by its name.
    list,
    /// This one, what it costs, Install.
    offer: Provider,
    installing: Provider,
    sign_in: Provider,
    /// Its field for an API key.
    key: Provider,
    signing_in: Provider,
    /// The project's agent is gone and another one works.
    instead: struct { gone: Provider, provider: Provider },
    /// This one works by now, while the one that is used is in the middle of a turn.
    ready: Provider,
    trouble: struct { provider: Provider, trouble: Trouble },
    /// The account the person chose can't be used: which one then?
    which_account: account_choice.Question,
};

/// The step without whom it is about.
pub const StageName = std.meta.Tag(Stage);

/// A click on the card, applied after the frame.
pub const Click = union(enum) {
    /// One of the person's accounts, for this project.
    use_account: account_choice.Pick,
    account: Account,
    list,
    pick: Provider,
    /// The same from Settings, which looked just now: what the card knows may be older.
    look_at: Provider,
    install: Provider,
    cancel,
    details,
    sign_in: Provider,
    /// What folds open under the button (`agent_card_more.zig`).
    more: agent_card_more.Click,
    /// From the field for a key to the ways again.
    back,
    send_key: Provider,
    send_code,
    open_link,
    copy_link,
    copy_command: Provider,
    page: Provider,
    look_again,
    use: Provider,
    /// Fold it: the chat box says what is missing.
    later,
    /// Bring it back.
    show,
};

/// What stands in the chat box while no agent answers (`AgentCard.inTheBox`): words where
/// the invitation is (null: the invitation stays), and a button where the model's name is.
pub const InTheBox = struct {
    words: ?[]const u8,
    button: []const u8 = "",
    click: Click = .show,
};

/// Why a look was started: what its answer leads to.
const After = union(enum) {
    /// The project opened.
    start,
    /// The person asked, or something may have changed.
    again,
    /// "Restart agent" (`startAgain`).
    restart: Provider,
    install: Provider,
    sign_in: Provider,
    /// The person stopped an install, which may have been done all the same.
    cancelled: Provider,
};

pub const AgentCard = struct {
    /// What the last look found; null before the first.
    computer: ?setup.Computer = null,
    looker: ?*setup.Looker = null,
    after: After = .again,
    install: ?*maker_install.Install = null,
    sign_in: ?*console_card.ConsoleProcess = null,
    signing_in_to: Provider = .claude,
    /// Whether the last sign-in said itself that it went well.
    signed_in_well: bool = false,
    /// This one works by now, and the other is in the middle of a turn: the person says
    /// when to change over.
    ready_beside: ?Provider = null,
    /// The agent the person is setting up, whatever else is there.
    picked: ?Provider = null,
    /// The one Install was pressed for where there was none: nobody has settings for it yet.
    brought: ?Provider = null,
    /// How they answered the question: the reason beside the recommendation.
    account: ?Account = null,
    listing: bool = false,
    /// The field for a key is open (`more.key_way`).
    keying: bool = false,
    /// The other ways to sign in, and the person's own set-up.
    more: agent_card_more.More = .{},
    trouble: ?struct { provider: Provider, trouble: Trouble } = null,
    /// The program's own words are shown.
    details: bool = false,
    /// "Later": it waits in the chat box until it is asked for.
    folded: bool = false,
    /// It has to come into view, from its title (`bringIntoView`).
    bring_into_view: bool = false,
    /// How tall it was when it was drawn last.
    height: f32 = 0,
    /// Since when an empty chat waits with its prompts for the first look (`ChatPane.promptsCome`).
    waits_since: ?f64 = null,
    /// The prompts came before it was known who is ready: the line over them stays as tall
    /// as any answer, so that they stay where they are (`drawReady`).
    line_holds: bool = false,
    code: [1024]u8 = @splat(0),
    key: [4096]u8 = @splat(0),
    /// Where the clicks go in a test: its own folders, its stand-in installer.
    look_options: ?setup.Options = null,
    install_options: maker_install.Options = .{},

    pub fn deinit(self: *AgentCard) void {
        self.dropRuns();
        if (self.looker) |looker| looker.destroy();
        self.looker = null;
        if (self.computer) |*computer| computer.deinit();
        self.computer = null;
        self.more.deinit();
        std.crypto.secureZero(u8, &self.key);
    }

    /// End and free an installer and a sign-in.
    fn dropRuns(self: *AgentCard) void {
        if (self.install) |one| one.destroy();
        self.install = null;
        self.endSignIn();
    }

    pub fn endSignIn(self: *AgentCard) void {
        if (self.sign_in) |process| process.destroy();
        self.sign_in = null;
        std.crypto.secureZero(u8, &self.code);
    }

    /// Another account is in use: what was looked at and begun was the old one's.
    pub fn forget(self: *AgentCard) void {
        self.endSignIn();
        if (self.looker) |looker| looker.destroy();
        self.looker = null;
        self.more.close();
        self.picked = null;
        self.ready_beside = null;
        self.trouble = null;
        self.listing = false;
        self.keying = false;
        self.folded = false;
    }

    /// Which step it is at, for `agent`.
    pub fn stage(self: *const AgentCard, agent: *const AgentSession) Stage {
        if (self.install) |one| if (one.ended == null) return .{ .installing = one.what.agent };
        if (self.sign_in != null) return .{ .signing_in = self.signing_in_to };
        if (self.looker != null and self.after != .cancelled) return .looking;
        if (self.ready_beside) |provider| return .{ .ready = provider };
        if (self.trouble) |now| return .{ .trouble = .{ .provider = now.provider, .trouble = now.trouble } };
        if (self.listing) return .list;
        if (self.picked == null or self.picked == agent.provider) if (account_choice.Question.of(agent)) |question| return .{ .which_account = question };
        const computer = &(self.computer orelse return .looking);
        if (self.picked) |provider| switch (computer.of(provider).condition) {
            .missing => return .{ .offer = provider },
            .signed_out => return if (self.keying) .{ .key = provider } else .{ .sign_in = provider },
            else => {},
        };
        return switch (computer.step(self.picked orelse agent.options.provider)) {
            // It works and does not run: its sign-in failed, or `/login` asked for it again.
            .use, .sign_in => |provider| if (self.keying) .{ .key = provider } else .{ .sign_in = provider },
            .instead => |both| .{ .instead = .{ .gone = both.gone, .provider = both.provider } },
            .repair => |what| .{ .trouble = .{ .provider = what.provider, .trouble = what.trouble } },
            .choose => .choose,
        };
    }

    /// Whether a message to `provider` may well be answered although the card asks for its
    /// sign-in; nothing in the chat may say then that it can't be. A signed-in one is signed
    /// in again on purpose (`/login`), and Codex's status misses a provider of the person's
    /// own. Not so once a turn has `failed` to sign in.
    pub fn mayAnswer(self: *const AgentCard, agent: *AgentSession, provider: Provider, failed: bool) bool {
        return !failed and provider == agent.provider and agent.isRunning() and self.canAnswer(agent, provider);
    }

    /// Whether the account `provider` runs with is signed in, or may work without: a CLI that
    /// nobody has set up on this computer before can't.
    fn canAnswer(self: *const AgentCard, agent: *const AgentSession, provider: Provider) bool {
        const computer = &(self.computer orelse return false);
        return switch (computer.of(provider).condition) {
            .ready => true,
            // An account the person made may name a folder with settings in it, whoever brought the program.
            .signed_out => discover.signInCommand(provider).works_signed_out and (self.brought != provider or agent.accounts.of(provider) != null),
            else => false,
        };
    }

    /// What the chat box says and offers meanwhile, or null where it is as always:
    /// `may_answer`, and the card itself is there to say the rest.
    pub fn inTheBox(self: *const AgentCard, agent: *const AgentSession, may_answer: bool) ?InTheBox {
        if (may_answer) return if (self.folded) .{ .words = null, .button = "Sign in" } else null;
        return switch (self.stage(agent)) {
            .looking => .{ .words = if (self.after == .again) "Looking for your agent…" else "Your agent is starting…" },
            .choose, .list, .offer, .instead => .{ .words = "First set up an agent (/ for commands)", .button = "Set up an agent" },
            .installing => .{ .words = "Your agent is being installed…", .button = "Show" },
            .sign_in, .key => |provider| .{
                .words = "First sign in to your agent",
                .button = "Sign in",
                .click = if (discover.signInCommand(provider).args != null) .{ .sign_in = provider } else .show,
            },
            .signing_in => .{ .words = "Go on in your browser…", .button = "Show" },
            .ready => .{ .words = "Another agent is ready", .button = "Show" },
            .trouble => .{ .words = "Your agent needs a hand first", .button = "Show" },
            .which_account => .{ .words = "First choose which account to use", .button = "Show" },
        };
    }

    /// Whether another agent is set up beside the one that runs: the chat goes on meanwhile.
    pub fn isBeside(self: *const AgentCard, agent: *AgentSession) bool {
        return self.worksNow(agent) and (self.listing or self.wantedOf(agent) != agent.provider);
    }

    fn worksNow(self: *const AgentCard, agent: *AgentSession) bool {
        const computer = &(self.computer orelse return false);
        return computer.of(agent.provider).condition == .ready and agent.isRunning();
    }

    /// Whether something of its own runs that a person waits for.
    pub fn works(self: *const AgentCard) bool {
        return self.sign_in != null or (self.install != null and self.install.?.ended == null);
    }

    // ── Once a frame ──

    /// Ask what runs whether it is done. Draws nothing.
    pub fn pump(self: *AgentCard, pane: *ChatPane, agent: *AgentSession) void {
        if (agent.looking and self.looker == null) self.look(pane, agent, .start);
        if (!agent.looking) self.ensureComputer(pane, agent);
        self.more.noteName(agent.accounts.nameOf(self.wantedOf(agent)));
        // Signed in or out in Settings: the card looks again, and a chat asks its agent.
        if (self.more.signInsMoved()) {
            if (!pane.setupNeeded()) pane.sign_in_checked_spawns = 0 else if (!self.works()) self.look(pane, agent, .again);
        }
        if (self.looker) |looker| {
            if (looker.poll()) |computer| {
                const after = self.after;
                looker.destroy();
                self.looker = null;
                self.looked(pane, agent, computer, after);
            } else if (looker.gaveUp()) {
                looker.destroy();
                self.looker = null;
                agent.looking = false;
            }
        }
        if (self.install) |one| if (one.ended == null) if (one.pump()) |ended| switch (ended) {
            .done => self.look(pane, agent, .{ .install = one.what.agent }),
            .failed => |trouble| self.trouble = .{ .provider = one.what.agent, .trouble = trouble },
        };
        if (self.sign_in) |process| if (process.snapshotStatus().status != .running) {
            const said = process.snapshotStatus();
            const provider = self.signing_in_to;
            self.signed_in_well = said.status == .exited and (said.exit_code orelse -1) == 0;
            if (said.status == .failed_to_start) {
                self.endSignIn();
                self.trouble = .{ .provider = provider, .trouble = .does_not_start };
            } else {
                self.more.ended(provider, process);
                self.endSignIn();
                self.look(pane, agent, .{ .sign_in = provider });
            }
        };
    }

    /// Somebody put something right outside the card.
    pub fn lookAgain(self: *AgentCard, pane: *ChatPane, agent: *AgentSession) void {
        self.look(pane, agent, .again);
    }

    /// Look at the computer, beside the window.
    fn look(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, after: After) void {
        if (self.looker != null) {
            // The one under way answers this too, unless it began before what is asked for.
            if (after == .again) return;
            self.looker.?.destroy();
            self.looker = null;
        }
        self.after = after;
        // A test names its computer; without one, its agent's own discoveries are all there is.
        agent.readAccounts();
        if (builtin.is_test and self.look_options == null) {
            const found = setup.Computer.ofDiscoveries(pane.allocator, agent.allDiscoveries()) catch return;
            return self.looked(pane, agent, found, after);
        }
        self.looker = setup.Looker.start(pane.allocator, self.look_options, agent.accounts.in_use) catch |err| {
            log.warn("could not look for an agent: {s}", .{@errorName(err)});
            agent.looking = false;
            return;
        };
    }

    /// A look came back.
    fn looked(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, computer: setup.Computer, after: After) void {
        if (self.computer) |*old| old.deinit();
        self.computer = computer;
        const now = &self.computer.?;
        // One that has answered in spite of its status is believed over it.
        for (&now.agents, std.enums.values(Provider)) |*known, provider| {
            if (known.condition == .signed_out and pane.answeredSignedOut(provider)) known.condition = .ready;
        }
        agent.takeLook(now) catch |err| {
            log.err("what was found is not used: {s}", .{@errorName(err)});
            return;
        };
        switch (after) {
            .start => {
                // Which account comes before whether it is signed in (`Stage.which_account`).
                if (agent.accountStopped() != null) return;
                self.startSession(pane, agent, agent.provider);
                if (now.of(agent.provider).condition != .ready and agent.available()) pane.setup_open = true;
            },
            .again => {
                const wanted = self.wantedOf(agent);
                switch (now.of(wanted).condition) {
                    .ready => self.begin(pane, agent, wanted),
                    // What was wrong may be another thing now, or gone. The card stood there
                    // because there was no agent; now it stays for the sign-in.
                    .signed_out => {
                        self.trouble = null;
                        pane.setup_open = true;
                        self.startSession(pane, agent, wanted);
                    },
                    .missing => self.trouble = null,
                    .too_old => self.trouble = .{ .provider = wanted, .trouble = .too_old },
                    .does_not_start => self.trouble = .{ .provider = wanted, .trouble = .does_not_start },
                    .no_answer => self.trouble = .{ .provider = wanted, .trouble = .no_answer },
                }
            },
            .restart => {
                const stopped = agent.accountStopped() != null;
                const ready = !stopped and now.of(agent.provider).condition == .ready;
                // An install or a sign-in under way goes on, and another agent is set up beside
                // one that is ready: the card stays about that.
                const about_this = !self.works() and (!ready or self.wantedOf(agent) == agent.provider);
                if (about_this) self.pick(agent.provider);
                if (!ready) self.bringUp(pane) else if (about_this) pane.setup_open = false;
                if (!stopped and self.canAnswer(agent, agent.provider)) pane.restartAgent(agent) catch |err| log.err("could not say how the restart went: {s}", .{@errorName(err)});
            },
            .install => |provider| {
                self.picked = provider;
                switch (now.of(provider).condition) {
                    .ready => self.begin(pane, agent, provider),
                    .signed_out => {
                        self.trouble = null;
                        pane.setup_open = true;
                        self.startSession(pane, agent, provider);
                    },
                    .missing => self.trouble = .{ .provider = provider, .trouble = .not_found_after },
                    // New, and stopped at its first start: this computer's protection.
                    .does_not_start => self.trouble = .{ .provider = provider, .trouble = .blocked },
                    .no_answer => self.trouble = .{ .provider = provider, .trouble = .no_answer },
                    .too_old => self.trouble = .{ .provider = provider, .trouble = .too_old },
                }
            },
            // Most often it is not there, and the card has said so.
            .cancelled => |provider| switch (now.of(provider).condition) {
                .missing, .too_old, .does_not_start, .no_answer => {},
                .signed_out => self.trouble = null,
                // Stopped, so nothing changes over by itself while another one works.
                .ready => if (self.isBeside(agent)) {
                    self.trouble = null;
                    self.ready_beside = provider;
                } else self.begin(pane, agent, provider),
            },
            // Both: a login that ran out leaves credentials behind that still say "signed in".
            .sign_in => |provider| if (now.of(provider).condition == .ready and self.signed_in_well) {
                self.begin(pane, agent, provider);
            } else {
                self.trouble = .{ .provider = provider, .trouble = .sign_in_ended };
            },
        }
    }

    /// **Start the project's agent when it can answer**, signed in or not. Codex's "signed
    /// out" speaks for its maker's own account and knows nothing of a provider the person set
    /// up in its settings: the card stands beside it, and a message goes out all the same. The
    /// others could only end at once.
    pub fn startSession(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, provider: Provider) void {
        // The look under way starts it.
        if (agent.looking) return;
        self.ensureComputer(pane, agent);
        if (provider != agent.provider or agent.isRunning() or !self.canAnswer(agent, provider)) return;
        // The person chooses another account first.
        if (agent.accountStopped() != null) return;
        // The trust card's answer starts it, and the server's address when that is there.
        if (!agent.available() or agent.trust == .pending or agent.mcp_url == null) return;
        agent.spawn() catch |err| log.err("agent not started: {s}", .{@errorName(err)});
        // Asked just now: the start need not ask again.
        pane.sign_in_checked_spawns = agent.spawns;
    }

    /// **Start the agent the person changed over to.** One that was signed out at the last look
    /// is looked at once more, for the person may have signed in elsewhere since: it starts if
    /// it can answer now, and else the card asks for its sign-in.
    pub fn startChosen(self: *AgentCard, pane: *ChatPane, agent: *AgentSession) !void {
        if (agent.looking or !agent.available() or agent.accountStopped() != null) return;
        if (self.computer) |*computer| if (computer.of(agent.provider).condition == .signed_out) {
            pane.setup_open = true;
            // An install or a sign-in under way goes on, and the card is about that.
            if (self.works()) return;
            self.pick(agent.provider);
            self.folded = false;
            return self.look(pane, agent, .again);
        };
        if (agent.trust != .pending) try agent.spawn();
    }

    /// **"Restart agent"**: looked at first, for a sign-in that is gone may be why it ended.
    /// It starts if it can answer, and else the card asks for what it needs (`looked`).
    pub fn startAgain(self: *AgentCard, pane: *ChatPane, agent: *AgentSession) void {
        // The look under way starts it.
        if (agent.looking or self.looker != null) return;
        // This one is meant, whichever else works by now.
        agent.options.provider = agent.provider;
        self.look(pane, agent, .{ .restart = agent.provider });
    }

    /// Whether "Restart agent" was pressed and zigame looks at the agent before it starts.
    pub fn isStartingAgain(self: *const AgentCard) bool {
        return self.looker != null and self.after == .restart;
    }

    /// The agent the card is about.
    fn wantedOf(self: *const AgentCard, agent: *const AgentSession) Provider {
        if (self.trouble) |now| return now.provider;
        return self.picked orelse agent.provider;
    }

    /// **It works: use it.** The card goes, the CLI starts, and one quiet line says so.
    /// A turn that runs is never cut off for it: the card says that this one is ready, and
    /// the person changes over when the turn is done.
    fn begin(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, provider: Provider) void {
        self.dropRuns();
        self.account = null;
        self.listing = false;
        self.keying = false;
        self.trouble = null;
        self.details = false;
        self.folded = false;
        const at_work = pane.isBusy() and agent.isRunning();
        self.ready_beside = if (at_work and provider != agent.provider) provider else null;
        self.picked = self.ready_beside;
        if (at_work) {
            pane.setup_open = self.ready_beside != null;
            return;
        }
        pane.useAgent(agent, provider) catch |err| log.err("could not start the agent: {s}", .{@errorName(err)});
    }

    // ── What happened elsewhere ──

    /// A turn of `provider` went well: whatever its status says, it can be talked to. True
    /// when that status said otherwise.
    pub fn noteWorks(self: *AgentCard, provider: Provider) bool {
        const computer = &(self.computer orelse return false);
        const known = &computer.agents[@backingInt(provider)];
        if (known.condition != .signed_out) return false;
        known.condition = .ready;
        return true;
    }

    /// A turn failed to sign in, or the CLI's own status says so.
    pub fn noteSignedOut(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, provider: Provider) void {
        self.ensureComputer(pane, agent);
        if (self.computer) |*computer| computer.agents[@backingInt(provider)].condition = .signed_out;
        self.trouble = null;
        self.picked = provider;
        self.folded = false;
    }

    /// The CLI ended at once because it does not know what the editor asks of it.
    pub fn noteTooOld(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, provider: Provider) void {
        self.ensureComputer(pane, agent);
        self.trouble = .{ .provider = provider, .trouble = .too_old };
        self.folded = false;
        pane.setup_open = true;
    }

    fn ensureComputer(self: *AgentCard, pane: *ChatPane, agent: *AgentSession) void {
        if (self.computer == null) self.computer = setup.Computer.ofDiscoveries(pane.allocator, agent.allDiscoveries()) catch null;
    }

    // ── Clicks ──

    pub fn apply(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, click: Click) !void {
        switch (click) {
            .use_account => |chosen| try account_choice.use(pane, agent, &chosen),
            .account => |account| {
                self.account = account;
                self.pick(account.provider());
            },
            // What is under way is not thrown away for a look at the others: it has its Cancel.
            .list => if (self.works()) self.bringUp(pane) else {
                self.trouble = null;
                self.keying = false;
                self.listing = true;
                self.bringUp(pane);
            },
            .pick => |provider| if (self.works()) self.bringUp(pane) else {
                self.ensureComputer(pane, agent);
                self.account = null;
                self.pick(provider);
                self.bringUp(pane);
                // One that works needs no card at all.
                if (self.computer) |*computer| if (computer.of(provider).condition == .ready) self.begin(pane, agent, provider);
            },
            .look_at => |provider| if (self.works()) self.bringUp(pane) else {
                self.account = null;
                self.pick(provider);
                self.bringUp(pane);
                self.look(pane, agent, .again);
            },
            .install => |provider| try self.startInstall(pane, provider),
            .cancel => {
                if (self.install) |one| if (one.ended == null) {
                    one.cancel();
                    // It may have been done in the moment of the click.
                    const done = one.ended.? == .done;
                    if (!done) self.trouble = .{ .provider = one.what.agent, .trouble = .cancelled };
                    self.look(pane, agent, if (done) .{ .install = one.what.agent } else .{ .cancelled = one.what.agent });
                };
                self.endSignIn();
            },
            .details => self.details = !self.details,
            .sign_in => |provider| self.startSignIn(pane, agent, provider, discover.signInCommand(provider).args orelse &.{}, null),
            .more => |one| try agent_card_more.apply(self, pane, agent, one),
            .back => {
                std.crypto.secureZero(u8, &self.key);
                self.keying = false;
            },
            .send_key => |provider| {
                const way = self.more.key_way orelse return;
                const key = std.mem.trim(u8, std.mem.sliceTo(&self.key, 0), " \t\r\n");
                if (key.len == 0) return;
                self.startSignIn(pane, agent, provider, way.how.key.args, key);
                std.crypto.secureZero(u8, &self.key);
            },
            .send_code => {
                const code = std.mem.trim(u8, std.mem.sliceTo(&self.code, 0), " \t\r\n");
                if (code.len == 0) return;
                const process = self.sign_in orelse return;
                process.sendLine(code) catch |err| {
                    log.warn("the code did not reach the sign-in: {s}", .{@errorName(err)});
                    return;
                };
                std.crypto.secureZero(u8, &self.code);
            },
            .open_link, .copy_link => {
                const process = self.sign_in orelse return;
                var buffer: [console_card.max_link_bytes]u8 = undefined;
                goTo(pane, process.linkText(&buffer), click == .copy_link);
            },
            .copy_command => |provider| if (self.computer) |*computer| goTo(pane, computer.about(provider).command, true),
            .page => |provider| goTo(pane, setup_offers.of(provider).page, false),
            .look_again => self.look(pane, agent, .again),
            .use => |provider| self.begin(pane, agent, provider),
            .later => if (self.worksNow(agent) and !pane.auth_error) {
                self.dropRuns();
                self.picked = null;
                self.ready_beside = null;
                self.listing = false;
                self.trouble = null;
                pane.setup_open = false;
            } else {
                self.folded = true;
            },
            .show => self.bringUp(pane),
        }
    }

    fn bringUp(self: *AgentCard, pane: *ChatPane) void {
        self.folded = false;
        self.bring_into_view = true;
        pane.setup_open = true;
    }

    fn pick(self: *AgentCard, provider: Provider) void {
        self.dropRuns();
        self.picked = provider;
        self.ready_beside = null;
        self.listing = false;
        self.keying = false;
        self.trouble = null;
        self.details = false;
        self.more.close();
    }

    fn startInstall(self: *AgentCard, pane: *ChatPane, provider: Provider) !void {
        var options = self.install_options;
        if (self.computer) |*computer| options.there = computer.there(provider);
        self.pick(provider);
        self.brought = if (options.there == null) provider else null;
        if (pane.fakeInstall()) options.argv = if (builtin.os.tag == .windows) &.{ "cmd.exe", "/c", "echo installed" } else &.{ "sh", "-c", "echo installed" };
        const one = try maker_install.Install.start(pane.allocator, pane.session.io, provider, options);
        self.install = one;
        // No room, no Node.js: seen before anything ran.
        if (one.ended) |ended| switch (ended) {
            .failed => |trouble| self.trouble = .{ .provider = provider, .trouble = trouble },
            .done => {},
        };
    }

    /// Run the CLI's own sign-in; `key` goes to its input, and nowhere else.
    pub fn startSignIn(self: *AgentCard, pane: *ChatPane, agent: *AgentSession, provider: Provider, args: []const []const u8, key: ?[]const u8) void {
        // An install under way goes on: it has its own Cancel.
        if (self.install) |one| if (one.ended == null) return self.bringUp(pane);
        self.pick(provider);
        self.folded = false;
        pane.setup_open = true;
        // Gemini CLI signs in in a terminal alone: the card says how (`drawSignIn`).
        if (args.len == 0) return;
        const executable = pane.providerExecutable(agent, provider) orelse return;
        self.more.begun(agent.accounts.of(provider), args, key != null);
        const process = agent_sign_in.start(pane.allocator, provider, executable, agent.accounts.of(provider), args, key) catch |err| {
            log.err("the sign-in did not start: {s}", .{@errorName(err)});
            self.trouble = .{ .provider = provider, .trouble = .does_not_start };
            return;
        };
        self.signing_in_to = provider;
        self.sign_in = process;
    }

    // ── Drawing ──

    /// Draw the card for `now` and answer the click on it. A line of text is a
    /// sentence; the first button is the step on.
    /// `at_work`: the agent that is used is in the middle of a turn. `may_answer`: see `mayAnswer`.
    pub fn draw(self: *AgentCard, now: Stage, at_work: bool, may_answer: bool) ?Click {
        const theme = ds.tokens.current;
        const fade = motion.fadeIn("agent_card", .sheet);
        defer fade.restore();
        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .expand = .horizontal });
        defer frame.deinit();
        bringIntoView(&self.bring_into_view, &self.height, frame.data());
        var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        return switch (now) {
            .looking => self.drawLooking(),
            .choose => drawChoose(),
            .list => self.drawList(),
            .offer => |provider| self.drawOffer(provider),
            .installing => |provider| self.drawInstalling(provider),
            .sign_in => |provider| self.drawSignIn(provider, may_answer),
            .key => |provider| self.drawKey(provider),
            .signing_in => |provider| self.drawSigningIn(provider),
            .instead => |both| drawInstead(both.gone, both.provider),
            .ready => |provider| drawBeside(provider, at_work),
            .trouble => |what| self.drawTrouble(what.provider, what.trouble),
            .which_account => |question| drawWhichAccount(question),
        };
    }

    fn drawLooking(self: *AgentCard) ?Click {
        var buffer: [128]u8 = undefined;
        switch (self.after) {
            .sign_in, .install, .restart => |provider| {
                title(std.fmt.bufPrint(&buffer, "Starting {s}", .{setup_offers.of(provider).name}) catch "Starting it");
                say(@src(), "One moment: zigame checks that it works.", .plain);
            },
            .start, .again, .cancelled => {
                title("Looking for a coding agent");
                say(@src(), "One moment: zigame looks at what is on this computer.", .plain);
            },
        }
        return null;
    }

    fn drawChoose() ?Click {
        const theme = ds.tokens.current;
        var click: ?Click = null;
        if (titleAndLater("Set up a coding agent", later_tag)) click = .later;
        say(@src(), setup_offers.what_is_an_agent, .plain);
        say(@src(), setup_offers.question, .strong);
        {
            // Two and two, each as wide as the other.
            var grid = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer grid.deinit();
            const accounts = std.enums.values(Account);
            var first: usize = 0;
            while (first < accounts.len) : (first += 2) {
                var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm, .equal_space = true }, .{ .id_extra = first, .expand = .horizontal });
                defer row.deinit();
                for (accounts[first..@min(first + 2, accounts.len)], first..) |account, index| {
                    if (layout.button(@src(), account.label(), .outlined).idExtra(index).tag(account_tags[index]).expand(.horizontal).draw()) click = .{ .account = account };
                }
            }
        }
        var row = buttons(@src());
        defer row.deinit();
        if (layout.lineButton(@src(), "Show every agent").tag(other_tag).draw()) click = .list;
        return click;
    }

    fn drawList(self: *AgentCard) ?Click {
        const theme = ds.tokens.current;
        var click: ?Click = null;
        if (titleAndLater("Pick an agent", later_tag)) click = .later;
        for (agent_api.offered_providers, 0..) |provider, index| {
            const offer = setup_offers.of(provider);
            var item = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = index, .expand = .horizontal });
            defer item.deinit();
            var buffer: [160]u8 = undefined;
            const state = if (self.computer) |*computer| computer.of(provider).condition.words() else "";
            {
                var text = wordsBeside(@src(), agent_tags[@backingInt(provider)]);
                defer text.deinit();
                say(@src(), std.fmt.bufPrint(&buffer, "{s}, by {s}: {s}", .{ offer.name, offer.maker, state }) catch offer.name, .plain);
            }
            if (layout.button(@src(), "Pick", .outlined).idExtra(index).gravityY(0.5).tag(agent_tags[@backingInt(provider)]).draw()) click = .{ .pick = provider };
        }
        return click;
    }

    fn drawOffer(self: *AgentCard, provider: Provider) ?Click {
        const offer = setup_offers.of(provider);
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        if (titleAndLater(std.fmt.bufPrint(&buffer, "{s}, by {s}", .{ offer.name, offer.maker }) catch offer.name, later_tag)) click = .later;
        if (self.account) |account| say(@src(), offer.why(account), .strong);
        say(@src(), offer.price, .plain);
        say(@src(), agent_session.approvalsSentence(agent_mod.capabilitiesOf(provider)), .plain);
        var line_buffer: [320]u8 = undefined;
        const age = setup_offers.ageWords(&buffer, offer);
        const checked = setup_offers.checkedWords(line_buffer[0..80], offer);
        var writer: std.Io.Writer = .fixed(line_buffer[80..]);
        writer.print("{s}{s}{s}", .{ age, if (age.len > 0) " " else "", checked }) catch {};
        say(@src(), writer.buffered(), .weak);
        if (self.computer) |*computer| if (computer.of(provider).found.other_program != null) say(@src(), "Another program with its name is on this computer. It stays as it is.", .weak);
        say(@src(), setup_offers.whatIsRun(&buffer, provider), .weak);
        {
            var row = buttons(@src());
            defer row.deinit();
            if (layout.button(@src(), "Install", .filled).tag(primary_tag).draw()) click = .{ .install = provider };
            if (layout.button(@src(), "Another agent", .ghost).tag(other_tag).draw()) click = .list;
        }
        {
            var row = buttons(@src());
            defer row.deinit();
            if (layout.lineButton(@src(), "See its prices").tag(page_tag).draw()) click = .{ .page = provider };
        }
        if (self.more.draw(provider, false)) |one| click = .{ .more = one };
        return click;
    }

    fn drawInstalling(self: *AgentCard, provider: Provider) ?Click {
        const theme = ds.tokens.current;
        const one = self.install.?;
        var click: ?Click = null;
        var buffer: [160]u8 = undefined;
        title(std.fmt.bufPrint(&buffer, "Installing {s}", .{setup_offers.of(provider).name}) catch "Installing");
        const progress = one.progress();
        dvui.progress(@src(), .{ .percent = progress.fraction() orelse 0 }, .{ .expand = .horizontal, .padding = dvui.Rect.all(0), .min_size_content = .{ .h = theme.space_sm } });
        say(@src(), progress.words(&buffer), .plain);
        if (self.details) drawOutput(one.process);
        // Its bar moves by itself, whatever the mouse does.
        dvui.refresh(null, @src(), null);
        var row = buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), "Cancel", .outlined).tag(cancel_tag).draw()) click = .cancel;
        if (detailsButton(self.details, true)) click = .details;
        return click;
    }

    fn drawSignIn(self: *AgentCard, provider: Provider, may_answer: bool) ?Click {
        const offer = setup_offers.of(provider);
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        if (titleAndLater(self.more.title(&buffer, provider), later_tag)) click = .later;
        const command = discover.signInCommand(provider);
        if (may_answer and self.computer.?.of(provider).condition == .signed_out) {
            say(@src(), std.fmt.bufPrint(&buffer, "{s} says you're not signed in. If it runs on a provider of your own, just write. Otherwise sign in with your {s} account in your browser; this card goes on by itself.", .{ offer.name, offer.account }) catch "", .plain);
        } else if (command.args == null) {
            say(@src(), command.explanation, .plain);
        } else {
            say(@src(), std.fmt.bufPrint(&buffer, "This opens {s}'s page in your browser. Sign in there with your {s} account and say yes to {s}; this card goes on by itself.", .{ offer.maker, offer.account, offer.name }) catch "", .plain);
        }
        {
            var row = buttons(@src());
            defer row.deinit();
            if (command.args == null) {
                if (layout.button(@src(), "Look again", .filled).tag(primary_tag).draw()) click = .look_again;
            } else if (layout.button(@src(), "Sign in", .filled).tag(primary_tag).draw()) click = .{ .sign_in = provider };
            if (layout.button(@src(), "Another agent", .ghost).tag(other_tag).draw()) click = .list;
        }
        if (self.more.draw(provider, true)) |one| click = .{ .more = one };
        return click;
    }

    fn drawKey(self: *AgentCard, provider: Provider) ?Click {
        const theme = ds.tokens.current;
        const offer = setup_offers.of(provider);
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        title(self.more.title(&buffer, provider));
        if (self.more.key_way) |way| {
            say(@src(), way.about, .plain);
            say(@src(), std.fmt.bufPrint(&buffer, "zigame hands it to {s}, which keeps it; zigame does not.", .{offer.name}) catch "", .plain);
            var group = parts(@src());
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer line.deinit();
            var cell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = key_tag });
            const field = ds.textInput(@src(), &self.key).size(.sm).password(true).placeholder(way.how.key.label).expand(.horizontal).draw();
            cell.deinit();
            if (layout.button(@src(), "Use it", .filled).gravityY(0.5).tag(send_key_tag).draw() or field.enter_pressed) click = .{ .send_key = provider };
        }
        var row = buttons(@src());
        defer row.deinit();
        if (layout.lineButton(@src(), "Back").tag(back_tag).draw()) click = .back;
        return click;
    }

    fn drawSigningIn(self: *AgentCard, provider: Provider) ?Click {
        const theme = ds.tokens.current;
        const offer = setup_offers.of(provider);
        const process = self.sign_in.?;
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        title(self.more.title(&buffer, provider));
        say(@src(), std.fmt.bufPrint(&buffer, "Go on in your browser: sign in there and say yes to {s}. This card notices when you are done.", .{offer.name}) catch "", .plain);
        if (self.more.drawCode(provider, process)) |one| click = .{ .more = one };
        var link_buffer: [console_card.max_link_bytes]u8 = undefined;
        const link = process.linkText(&link_buffer);
        if (link.len > 0) {
            var group = parts(@src());
            defer group.deinit();
            say(@src(), "No browser? Open the page from here, or copy its address into one:", .weak);
            // Whole: it has no spaces, and breaks where the card ends.
            theme_dvui.words(@src(), link, .{ .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = theme.text_secondary }, .padding = dvui.Rect.all(0), .tag = link_tag });
            var row = buttons(@src());
            defer row.deinit();
            if (layout.button(@src(), "Open the page", .outlined).tag(open_link_tag).draw()) click = .open_link;
            if (layout.button(@src(), "Copy", .ghost).tag(copy_link_tag).draw()) click = .copy_link;
        }
        if (process.acceptsInput() and !agent_card_more.showsCode(process)) {
            var group = parts(@src());
            defer group.deinit();
            say(@src(), "If the browser shows a code, paste it here:", .weak);
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer line.deinit();
            var cell = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = code_tag });
            const field = ds.textInput(@src(), &self.code).size(.sm).placeholder("Paste the code").expand(.horizontal).draw();
            cell.deinit();
            if (layout.button(@src(), "Send", .outlined).gravityY(0.5).tag(send_code_tag).draw() or field.enter_pressed) click = .send_code;
        }
        if (self.details) drawOutput(process);
        {
            var row = buttons(@src());
            defer row.deinit();
            if (layout.button(@src(), "Start again", .outlined).tag(again_tag).draw()) click = .{ .more = .{ .provider = provider, .what = .again } };
            if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).draw()) click = .cancel;
        }
        {
            var row = buttons(@src());
            defer row.deinit();
            if (detailsButton(self.details, false)) click = .details;
        }
        if (self.more.drawTerminal(provider)) |one| click = .{ .more = one };
        return click;
    }

    /// `provider` came to work while the other one is in the middle of a turn.
    fn drawBeside(provider: Provider, at_work: bool) ?Click {
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        const name = setup_offers.of(provider).name;
        if (titleAndLater(std.fmt.bufPrint(&buffer, "{s} is ready", .{name}) catch name, later_tag)) click = .later;
        say(@src(), if (at_work)
            "Your agent is still at work and goes on. When it is done you can change over here; each agent keeps its own conversation."
        else
            "You can change over now. Each agent keeps its own conversation, and both work on this project.", .plain);
        var row = buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), std.fmt.bufPrint(&buffer, "Use {s}", .{name}) catch name, .filled).disabled(at_work).tag(primary_tag).draw()) click = .{ .use = provider };
        return click;
    }

    fn drawInstead(gone: Provider, provider: Provider) ?Click {
        var click: ?Click = null;
        var buffer: [320]u8 = undefined;
        const there = setup_offers.of(provider).name;
        const missing = setup_offers.of(gone).name;
        if (titleAndLater(std.fmt.bufPrint(&buffer, "{s} is not here", .{missing}) catch missing, later_tag)) click = .later;
        say(@src(), std.fmt.bufPrint(&buffer, "This project was worked on with {s}, which is not on this computer. {s} is, and it can go on with the same project.", .{ missing, there }) catch "", .plain);
        {
            var row = buttons(@src());
            defer row.deinit();
            if (layout.button(@src(), std.fmt.bufPrint(&buffer, "Use {s}", .{there}) catch there, .filled).tag(primary_tag).draw()) click = .{ .use = provider };
        }
        var row = buttons(@src());
        defer row.deinit();
        var other: [96]u8 = undefined;
        if (layout.lineButton(@src(), std.fmt.bufPrint(&other, "Get {s}", .{missing}) catch missing).tag(other_tag).draw()) click = .{ .pick = gone };
        return click;
    }

    fn drawWhichAccount(question: account_choice.Question) ?Click {
        var click: ?Click = null;
        if (titleAndLater("Which account?", later_tag)) click = .later;
        say(@src(), question.why, .plain);
        if (account_choice.drawList(question)) |chosen| click = .{ .use_account = chosen };
        var row = buttons(@src());
        defer row.deinit();
        if (layout.lineButton(@src(), "Look again").tag(again_tag).draw()) click = .look_again;
        if (layout.button(@src(), "Another agent", .ghost).tag(other_tag).draw()) click = .list;
        return click;
    }

    fn drawTrouble(self: *AgentCard, provider: Provider, trouble: Trouble) ?Click {
        var click: ?Click = null;
        const offer = setup_offers.of(provider);
        var about = if (self.computer) |*computer| computer.about(provider) else setup.aboutOffer(provider);
        const process = if (self.install) |one| one.process else null;
        if (self.install) |one| one.tell(&about);
        var buffer: [setup_trouble.max_sentence]u8 = undefined;
        if (titleAndLater(std.fmt.bufPrint(&buffer, "{s} is not ready yet", .{offer.name}) catch offer.name, later_tag)) click = .later;
        const its_own_words = trouble == .sign_in_ended and self.more.why.len > 0;
        say(@src(), if (its_own_words) self.more.why else setup_trouble.sentence(&buffer, trouble, about), .plain);
        const by_command = about.command.len > 0 and (trouble == .too_old or trouble == .does_not_start);
        if (by_command and commandToCopy(about.command, copy_command_tag)) click = .{ .copy_command = provider };
        if (self.details) drawOutput(process);
        {
            var row = buttons(@src());
            defer row.deinit();
            const next = trouble.next(about);
            if (layout.button(@src(), next.label(), .filled).tag(primary_tag).draw()) click = switch (next) {
                .try_again, .update, .reinstall => .{ .install = provider },
                .look_again => .look_again,
                .sign_in => .{ .sign_in = provider },
                .other_agent => .list,
            };
            if (next != .other_agent and layout.button(@src(), "Another agent", .ghost).tag(other_tag).draw()) click = .list;
        }
        if (process != null) {
            var row = buttons(@src());
            defer row.deinit();
            if (detailsButton(self.details, false)) click = .details;
        }
        // Another way in, or a program that is somewhere else.
        const more = switch (trouble) {
            .sign_in_ended => self.more.draw(provider, true),
            .too_old, .does_not_start, .no_answer, .not_found_after, .blocked => self.more.draw(provider, false),
            else => null,
        };
        if (more) |one| click = .{ .more = one };
        return click;
    }
};

// ─── Small parts, the Git card's too ─────────────────────────────────────────

/// **Bring a card into view, while `wanted`.** It is as tall as it was drawn last (`height`):
/// a new one has no height on its first pass, and the talk under it, which stays where it is
/// read, would push it out again as it grows. So it is brought there until it stands.
pub fn bringIntoView(wanted: *bool, height: *f32, card: *const dvui.WidgetData) void {
    const now = card.rect.h;
    if (wanted.*) {
        scrollToTop(card);
        wanted.* = now < 1 or @abs(now - height.*) >= 1;
    }
    height.* = now;
}

/// Scroll the chat to a card, from its title. One that hangs over both ends of the list is moved
/// by nothing: no more of it is asked for than there is room, and that is its title and what follows.
fn scrollToTop(card: *const dvui.WidgetData) void {
    var rect = card.rectScale().r;
    if (dvui.tagGet(chat_pane.messages_tag)) |list| rect.h = @min(rect.h, list.rect.h);
    dvui.scrollTo(.{ .screen_rect = rect });
}

/// The first line of a card.
pub fn title(text: []const u8) void {
    // Not a label: a long name wraps in the narrow chat where a label would end in "…".
    theme_dvui.words(@src(), text, .{ .padding = dvui.Rect.all(0), .font = dvui.themeGet().font_title, .color_text = .{ .color = ds.tokens.current.text_primary } });
}

/// A sentence on a card.
pub fn say(src: std.builtin.SourceLocation, text: []const u8, weight: enum { strong, plain, weak }) void {
    if (text.len == 0) return;
    const theme = ds.tokens.current;
    theme_dvui.words(src, text, .{
        .padding = dvui.Rect.all(0),
        .font = if (weight == .strong) ds.fontMedium(theme.font_size_md) else ds.font(theme.font_size_md),
        .color_text = .{ .color = switch (weight) {
            .strong => theme.text_primary,
            .plain => theme.text_secondary,
            .weak => theme.text_muted,
        } },
    });
}

/// A row of buttons: two at most, or the narrowest chat cuts the last.
pub fn buttons(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = ds.tokens.current.space_sm }, .{ .expand = .horizontal });
}

/// The title with **Later** at its end, in the same place on every step: the card then
/// waits in the chat box, and never comes back by itself. Answers a click on it.
pub fn titleAndLater(text: []const u8, tag: []const u8) bool {
    var head = parts(@src());
    defer head.deinit();
    var row = buttons(@src());
    defer row.deinit();
    {
        var cell = wordsBeside(@src(), tag);
        defer cell.deinit();
        title(text);
    }
    return layout.button(@src(), "Later", .ghost).gravityY(0.5).tag(tag).draw();
}

/// The words of a row with one button after them, tagged `tag`: as wide as that leaves
/// them. Words ask for the width of their longest line, and a row gives a later child
/// what is left: in the narrowest chat that was nine pixels of button.
fn wordsBeside(src: std.builtin.SourceLocation, tag: []const u8) *dvui.BoxWidget {
    const theme = ds.tokens.current;
    const button = if (dvui.tagGet(tag)) |found| dvui.minSizeGet(found.id) else null;
    const taken = if (button) |size| size.w else 64;
    const room = layout.snapDown(@max(0, dvui.parentGet().data().contentRect().w - theme.space_sm - taken));
    return dvui.box(src, .{ .dir = .vertical }, .{ .min_size_content = .{ .w = room, .h = 0 }, .max_size_content = .width(room), .gravity_y = 0.5 });
}

/// A command that the person types in a terminal, whole, with **Copy** beside it, tagged
/// `tag`. Answers a click on that.
pub fn commandToCopy(command: []const u8, tag: []const u8) bool {
    const theme = ds.tokens.current;
    var group = parts(@src());
    defer group.deinit();
    var row = buttons(@src());
    defer row.deinit();
    {
        var cell = wordsBeside(@src(), tag);
        defer cell.deinit();
        theme_dvui.words(@src(), command, .{ .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = theme.text_primary }, .padding = dvui.Rect.all(0), .tag = command_tag });
    }
    return layout.button(@src(), "Copy", .outlined).gravityY(0.5).tag(tag).draw();
}

/// Lines that belong together. A row in it is no row of the card's own buttons, so the
/// two need no common edge.
fn parts(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical, .gap = ds.tokens.current.space_sm }, .{ .expand = .horizontal });
}

/// `after`: another button stands before it in its row.
fn detailsButton(open: bool, after: bool) bool {
    const label = if (open) "Hide details" else "Details";
    const one = if (after) layout.button(@src(), label, .ghost) else layout.lineButton(@src(), label);
    return one.tag(details_tag).draw();
}

/// Lines of a program's own words that are shown.
const shown_lines = 8;

/// The last of what a program printed, for whoever can use it.
pub fn drawOutput(process: ?*console_card.ConsoleProcess) void {
    const theme = ds.tokens.current;
    const one = process orelse return;
    var bytes: [4096]u8 = undefined;
    var spans: [shown_lines]console_card.ConsoleProcess.LineSpan = undefined;
    const copy = one.copyLines(&bytes, &spans);
    var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .background = true, .color_fill = .{ .color = theme.surface_1 }, .corners = dvui.CornerRect.round(theme.radius_sm), .padding = ds.padding(theme.space_sm) });
    defer box.deinit();
    theme_dvui.words(@src(), one.commandText(), .{ .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = theme.text_muted }, .padding = dvui.Rect.all(0) });
    const line_src = @src();
    for (copy.spans, 0..) |span, index| {
        theme_dvui.words(line_src, bytes[span.start..][0..span.len], .{ .id_extra = index, .font = ds.fontMono(theme.font_size_sm), .color_text = .{ .color = theme.text_secondary }, .padding = dvui.Rect.all(0) });
    }
}

/// Open `text` in the browser, or copy it: a test's recorder in place of both.
pub fn goTo(pane: *ChatPane, text: []const u8, copy: bool) void {
    if (text.len == 0) return;
    if (pane.link_recorder) |recorder| {
        if (copy) LinkRecorder.keep(&recorder.copied_buffer, &recorder.copied_len, text) else LinkRecorder.keep(&recorder.opened_buffer, &recorder.opened_len, text);
        return;
    }
    if (!copy and dvui.openURL(.{ .url = text })) return;
    // No browser to be opened from here: its address, for one that is.
    dvui.clipboardTextSet(text);
    if (!copy) pane.convo.appendSystem("No browser opened from here. The address is on the clipboard: paste it into one.") catch {};
}

/// Said while zigame looks at the computer, in the place of who is ready.
pub const looking_words = "Looking for your coding agent…";

/// **The quiet line over an empty chat**: the agent that is used, and the other one
/// that works as well, a click away. Answers that click. To a `newcomer` it also says
/// what a request uses: true of a plan, a key that pays by use and a company's gateway.
/// While zigame looks for them it says that, in the same place and as tall as any answer
/// from the first frame. The row stays so tall if it `has_prompts` under it by then.
pub fn drawReady(card: *AgentCard, agent: *const AgentSession, newcomer: bool, has_prompts: bool) ?Provider {
    if (!agent.looking and !agent.available()) return null;
    if (agent.looking and has_prompts) card.line_holds = true;
    const theme = ds.tokens.current;
    const other = if (agent.looking) null else otherThatWorks(card, agent.provider);
    const tallest = if (agent.looking or card.line_holds) tallestLine(newcomer) else 0;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snapUp(@max(layout.control_height, tallest)) }, .tag = ready_tag });
    defer row.deinit();
    {
        var cell = if (other == null) dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5 }) else wordsBeside(@src(), use_other_tag);
        defer cell.deinit();
        // The answer begins on the line on which it said that zigame looks.
        var place = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = tallest } });
        defer place.deinit();
        var buffer: [192]u8 = undefined;
        say(@src(), if (agent.looking) looking_words else readyLine(&buffer, agent.provider, newcomer), .weak);
    }
    const there = other orelse return null;
    var label: [96]u8 = undefined;
    if (layout.button(@src(), useWords(&label, there), .ghost).gravityY(0.5).tag(use_other_tag).draw()) return there;
    return null;
}

fn readyLine(buffer: *[192]u8, provider: Provider, newcomer: bool) []const u8 {
    if (!newcomer or !setup.tellsItsSignIn(provider)) return setup.readyWords(buffer, provider);
    return std.fmt.bufPrint(buffer, "{s} is ready. Each request uses the account you have for it: a part of its plan, or money if you pay by use.", .{setup_offers.of(provider).name}) catch "";
}

fn useWords(buffer: *[96]u8, provider: Provider) []const u8 {
    return std.fmt.bufPrint(buffer, "Use {s}", .{setup_offers.of(provider).name}) catch "";
}

/// How tall the line is with the longest that it can say, beside the widest button.
fn tallestLine(newcomer: bool) f32 {
    const theme = ds.tokens.current;
    var button: f32 = 0;
    for (agent_api.offered_providers) |provider| {
        var label: [96]u8 = undefined;
        button = @max(button, ds.fontBold(theme.font_size_sm).textSize(useWords(&label, provider)).w);
    }
    // The button's own insets and its border.
    const taken = theme.space_sm + button + 2 * (theme.space_md + theme.border_width);
    const room = dvui.parentGet().data().contentRect().w - taken;
    var tallest: f32 = 0;
    for (agent_api.offered_providers) |provider| {
        var buffer: [192]u8 = undefined;
        tallest = @max(tallest, theme_dvui.wordsHeight(readyLine(&buffer, provider, newcomer), ds.font(theme.font_size_md), room));
    }
    return tallest;
}

/// Of the other agents that work, the one used last.
fn otherThatWorks(card: *const AgentCard, used: Provider) ?Provider {
    const computer = &(card.computer orelse return null);
    var found: ?Provider = null;
    for (agent_api.offered_providers) |provider| {
        if (provider == used or computer.of(provider).condition != .ready) continue;
        if (found == null or computer.of(provider).used_s > computer.of(found.?).used_s) found = provider;
    }
    return found;
}

test {
    _ = @import("agent_card_tests.zig");
}
