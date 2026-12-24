//! **The card about Git**, for a computer without it (`agent/setup_git.zig`): what is
//! lost, one button that brings it, and nothing in the way meanwhile.
//!
//! It comes once by itself, when an agent works and before anything is waiting for the
//! person; **Later** puts it away for good. The strip over the chat still says why there
//! is no history, and its **Set up Git** brings the card back. Nothing goes to the
//! network before Install.
//!
//! Once Git is there the open game's history begins at once, by the same op and with the same
//! words as **Start one** in the list of checkpoints (docs/HISTORY.md → "A project without a
//! history"): whoever pressed Install here asked for it. Any other game has that button.
//!
//! Like the agent's card: `pump` once a frame asks what runs, `draw` only draws and
//! answers a click, `apply` does it.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_card = @import("agent_card.zig");
const chat_history_actions = @import("chat_history_actions.zig");
const chat_history_sheet = @import("chat_history_sheet.zig");
const chat_waiting = @import("chat_waiting.zig");
const git_process = @import("../util/git_process.zig");
const layout = @import("layout.zig");
const maker_install = @import("../agent/maker_install.zig");
const motion = @import("motion.zig");
const setup_git = @import("../agent/setup_git.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const theme_dvui = @import("theme_dvui.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;

const log = @import("../util/log.zig").scoped(.chat);

const Trouble = setup_trouble.Trouble;

pub const card_tag = "git-card";
pub const primary_tag = "git-card-primary";
pub const later_tag = "git-card-later";
pub const cancel_tag = "git-card-cancel";
pub const details_tag = "git-card-details";
pub const copy_tag = "git-card-copy";
pub const window_tag = "git-card-window";
/// The strip's own button that brings the card back.
pub const strip_tag = "git-card-strip";
/// The same on the sheet of checkpoints, which may be open with it.
pub const sheet_tag = "git-card-sheet";

/// What the chat says once it is there. How the history began is said by who begins one.
pub const here_now = "Git is here.";

/// Said before it is brought: a repository in somebody's folder is their decision.
pub const then_words = "Once it is here, a game without a history gets one: what is in its folder now is the first checkpoint.";

/// Said over the reason, where Git is here and could not take the game in.
pub const not_begun_words = "This game's history did not begin, so nothing can be taken back yet.";

/// Said when "Look again" found none.
pub const not_yet_words = "There is no Git here yet. Has the command run to its end?";
/// And when it found the one that does not work.
pub const same_one_words = "It is still the same one.";

/// What is on the card.
pub const Stage = enum { offer, installing, apple, trouble, beginning, no_history };

/// A click on it, or on the strip's button.
pub const Click = enum { show, later, install, cancel, look_again, begin, copy, details };

/// How often the card looks for Git by itself while Apple's window is open.
const look_every_ms = 2000;

pub const GitCard = struct {
    open: bool = false,
    /// It has been up in this run, by itself or asked for.
    came: bool = false,
    install: ?*maker_install.Install = null,
    trouble: ?Trouble = null,
    details: bool = false,
    /// Apple's window was asked for.
    apple: bool = false,
    /// What macOS said in place of opening it.
    refused: [300]u8 = undefined,
    refused_len: usize = 0,
    /// The Git that is here, once it was asked, and what it is to blame for (`whatIsWrong`).
    here: ?setup_git.Here = null,
    fault: ?setup_git.Fault = null,
    /// Git is here and takes the game in, off the frame (`Session.history_start`).
    begins: bool = false,
    /// It could not: `ChatPane.history_start_problem` says why.
    not_begun: bool = false,
    short: [setup_git.max_short]u8 = undefined,
    /// "Look again" found none.
    not_yet: bool = false,
    looked_ms: i64 = 0,
    bring_into_view: bool = false,
    /// What was on it when it was last drawn, and how tall it was.
    shown: ?Stage = null,
    height: f32 = 0,
    /// What to type on a Linux; read once (`setup_git.command`).
    command: ?[]const u8 = null,
    /// A test's: its stand-in installer, where Git is looked for, and the way of
    /// another system.
    install_options: maker_install.Options = .{},
    where: git_process.Where = .{},
    way: setup_git.Way = setup_git.way,

    pub fn deinit(self: *GitCard) void {
        self.dropInstall();
    }

    fn dropInstall(self: *GitCard) void {
        if (self.install) |one| one.destroy();
        self.install = null;
    }

    pub fn stage(self: *const GitCard) Stage {
        if (self.install) |one| if (one.ended == null) return .installing;
        if (self.trouble != null or self.refused_len > 0) return .trouble;
        if (self.begins) return .beginning;
        // An old Git that refused it is what is to be mended (`fault`).
        if (self.not_begun and self.fault == null) return .no_history;
        return if (self.apple) .apple else .offer;
    }

    /// Whether the next frame brings it into view: it stands over the conversation, and is
    /// read from its title, however low the chat is (`chat_transcript.drawStanding`). So is
    /// each step of it, but in a talk, which its steps do not take the person away from.
    pub fn comes(self: *const GitCard, pane: *const ChatPane) bool {
        if (!self.open) return false;
        if (self.bring_into_view or self.shown == null) return true;
        return self.shown != self.stage() and !pane.hasUserMessage();
    }

    /// Whether this project has no history because there is no Git, or none that works.
    pub fn isNeeded(pane: *const ChatPane) bool {
        if (pane.history_problem.len == 0) return false;
        return pane.git_card.fault != null or std.mem.eql(u8, pane.history_problem, chat_history_actions.no_git);
    }

    /// What the strip says of a Git that is here, after it answered with `err`; null when it
    /// is not to blame. It is started once for this, and not again before somebody presses
    /// Look again: a good one is not asked for each project.
    pub fn whatIsWrong(self: *GitCard, pane: *const ChatPane, err: anyerror) ?[]const u8 {
        self.fault = null;
        if (err != error.GitFailed and err != error.NotARepository) return null;
        if (self.here == null) self.here = setup_git.ask(pane.allocator, pane.session.io, self.where);
        const fault = (self.here orelse return null).fault orelse return null;
        // An old one tells a project without a history as well as any, unless it could not
        // begin one.
        if (fault == .too_old and err == error.NotARepository and !self.not_begun) return null;
        self.fault = fault;
        return fault.short(&self.short);
    }

    fn isOurs(self: *const GitCard) bool {
        return if (self.here) |here| here.is_ours else false;
    }

    /// Between two frames: come up when it is time, and ask what runs whether it is done.
    pub fn pump(self: *GitCard, pane: *ChatPane) void {
        if (self.begins or (self.not_begun and pane.session.history_start.busy())) return self.followStart(pane);
        // "Start one" or the agent began it in the meantime.
        if (self.not_begun and !pane.history_missing) return self.done(pane);
        if (self.install) |one| if (self.trouble == null) if (one.pump()) |ended| switch (ended) {
            .done => self.look(pane),
            .failed => |trouble| self.trouble = trouble,
        };
        if (self.apple) {
            const now = std.Io.Timestamp.now(pane.session.io, .awake).toMilliseconds();
            if (now - self.looked_ms < look_every_ms) return;
            self.looked_ms = now;
            if (self.isHere(pane) orelse false) self.arrived(pane);
            return;
        }
        if (!self.came and isNeeded(pane)) self.offer(pane);
    }

    /// Once by itself: an agent works, so there is something to take back, and nothing
    /// else is asked.
    fn offer(self: *GitCard, pane: *ChatPane) void {
        const store = pane.settings_store orelse return;
        if (store.current.git_offered) {
            self.came = true;
            return;
        }
        if (pane.mode != .live or pane.agentNeed() != .nothing or pane.mode.live.looking) return;
        if (pane.trust_prompt != null or pane.isBusy() or chat_waiting.standing(pane)) return;
        store.current.git_offered = true;
        store.save();
        self.came = true;
        self.open = true;
    }

    /// Whether this computer has a Git; null when nobody may look.
    pub fn isHere(self: *const GitCard, pane: *const ChatPane) ?bool {
        return setup_git.isHere(pane.allocator, pane.session.io, self.where);
    }

    /// After an install, or "Look again".
    fn look(self: *GitCard, pane: *ChatPane) void {
        if (self.isHere(pane) orelse false) return self.arrived(pane);
        if (self.way == .install) self.trouble = .not_found_after else self.not_yet = true;
    }

    /// It is there: the history of this game begins, and the card goes.
    fn arrived(self: *GitCard, pane: *ChatPane) void {
        // Done with, or it would arrive again at the next frame (`pump`).
        self.dropInstall();
        git_process.forget(pane.session.io);
        self.here = null;
        // One that does not start begins no history; an old one may, unless it is still the
        // one that refused something.
        const refused_before = if (self.fault) |fault| fault == .too_old else false;
        if (self.whatIsWrong(pane, if (refused_before) error.GitFailed else error.NotARepository) != null) {
            self.apple = false;
            pane.history_revision = null;
            return;
        }
        pane.convo.appendSystem(here_now) catch |err| log.err("Git is here, and the chat could not say so: {s}", .{@errorName(err)});
        self.begin(pane);
    }

    fn begin(self: *GitCard, pane: *ChatPane) void {
        self.not_begun = false;
        self.apple = false;
        self.begins = true;
        chat_history_actions.applyStartHistory(pane) catch |err| log.err("the history begins, and the chat could not say so: {s}", .{@errorName(err)});
        self.followStart(pane);
    }

    /// Whether git is through with the first checkpoint, and how it ended. That it began is
    /// said in the chat (`chat_history_actions.pumpHistoryStart`), as for "Start one".
    fn followStart(self: *GitCard, pane: *ChatPane) void {
        self.begins = pane.session.history_start.busy() or pane.session.history_start.news != null;
        if (self.begins) return;
        chat_history_actions.refreshHistory(pane);
        if (!pane.history_missing) return self.done(pane);
        // Where the agent had begun it, only the agent heard why there is none.
        if (pane.history_start_problem.len == 0) chat_history_actions.historyDidNotStart(pane, error.GitFailed);
        self.not_begun = true;
        // Read again: an old Git is to blame now (`whatIsWrong`).
        pane.history_revision = null;
        chat_history_actions.refreshHistory(pane);
    }

    /// This game has a history: the card goes.
    fn done(self: *GitCard, pane: *ChatPane) void {
        if (self.open) pane.stick_to_bottom = true;
        self.dropInstall();
        self.* = .{ .came = true, .install_options = self.install_options, .where = self.where, .way = self.way };
    }

    /// A click, after the frame it was drawn in.
    pub fn apply(self: *GitCard, pane: *ChatPane, click: Click) !void {
        switch (click) {
            .show => {
                self.open = true;
                self.came = true;
                self.bring_into_view = true;
            },
            // The conversation goes on where it is written; an empty chat begins again.
            .later => {
                self.open = false;
                pane.stick_to_bottom = true;
                if (pane.convo.entries.items.len == 0) pane.scroll.asked = .top;
            },
            .details => self.details = !self.details,
            .cancel => if (self.install) |one| {
                one.cancel();
                // It may have been done in the moment of the click.
                const was_done = one.ended.? == .done;
                self.dropInstall();
                if (was_done) self.look(pane);
            } else {
                self.apple = false;
            },
            .look_again => {
                self.trouble = null;
                self.refused_len = 0;
                self.not_yet = false;
                const did_not_work = self.fault != null;
                self.look(pane);
                if (did_not_work and self.open and self.fault != null) self.not_yet = true;
            },
            .begin => self.begin(pane),
            .copy => agent_card.goTo(pane, self.linuxCommand(pane), true),
            .install => {
                self.dropInstall();
                self.trouble = null;
                self.refused_len = 0;
                switch (self.way) {
                    .install => {
                        const one = try maker_install.Install.startGit(pane.allocator, pane.session.io, self.install_options);
                        self.install = one;
                        if (one.ended) |ended| if (ended == .failed) {
                            self.trouble = ended.failed;
                        };
                    },
                    .apple => self.askApple(pane),
                    .command => self.look(pane),
                }
            },
        }
    }

    /// Apple's own window. It goes on by itself; the card looks for what it brings.
    fn askApple(self: *GitCard, pane: *ChatPane) void {
        self.looked_ms = 0;
        const refused = setup_git.askApple(pane.allocator, pane.session.io, self.install_options.argv orelse &setup_git.apple_command) catch |err| {
            log.warn("Apple's window for its developer tools did not open: {s}", .{@errorName(err)});
            self.apple = false;
            self.trouble = .blocked;
            return;
        };
        self.apple = refused == null;
        const said = refused orelse return;
        defer pane.allocator.free(said);
        // "Already installed": then there may be one by now.
        if (self.isHere(pane) orelse false) return self.arrived(pane);
        // Cut between two letters, where it is longer than the card has room for.
        self.refused_len = @min(said.len, self.refused.len);
        while (self.refused_len > 0 and self.refused_len < said.len and said[self.refused_len] & 0xC0 == 0x80) self.refused_len -= 1;
        @memcpy(self.refused[0..self.refused_len], said[0..self.refused_len]);
    }

    fn linuxCommand(self: *GitCard, pane: *const ChatPane) []const u8 {
        if (self.command) |known| return known;
        self.command = setup_git.command(pane.allocator, pane.session.io, self.where.path) catch "";
        return self.command.?;
    }

    // ── Drawing ──

    pub fn draw(self: *GitCard, pane: *const ChatPane) ?Click {
        self.bring_into_view = self.comes(pane);
        self.shown = if (self.open) self.stage() else null;
        if (!self.open) return null;
        const theme = ds.tokens.current;
        const fade = motion.fadeIn("git_card", .sheet);
        defer fade.restore();
        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .expand = .horizontal });
        defer frame.deinit();
        agent_card.bringIntoView(&self.bring_into_view, &self.height, frame.data());
        var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        return switch (self.stage()) {
            .offer => self.drawOffer(pane),
            .installing => self.drawInstalling(),
            .apple => drawApple(),
            .trouble => self.drawTrouble(pane),
            .beginning => drawBeginning(),
            .no_history => drawNoHistory(pane),
        };
    }

    fn drawOffer(self: *GitCard, pane: *const ChatPane) ?Click {
        var click: ?Click = null;
        if (agent_card.titleAndLater("Set up Git", later_tag)) click = .later;
        if (self.fault) |fault| if (!self.isOurs()) return self.drawFault(pane, fault) orelse click;
        var buffer: [setup_git.max_words]u8 = undefined;
        agent_card.say(@src(), if (self.fault) |fault| fault.words(&buffer, self.way, true, "") else setup_git.lost, .plain);
        const typed = if (self.way == .command) self.linuxCommand(pane) else "";
        agent_card.say(@src(), if (self.way == .command and typed.len == 0) setup_git.any_manager else setup_git.whatIsRun(self.way), .weak);
        if (typed.len > 0 and agent_card.commandToCopy(typed, copy_tag)) click = .copy;
        agent_card.say(@src(), then_words, .weak);
        if (self.not_yet) agent_card.say(@src(), not_yet_words, .plain);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        if (self.way == .command) {
            if (layout.button(@src(), "Look again", .filled).tag(primary_tag).draw()) click = .look_again;
        } else if (layout.button(@src(), "Install", .filled).tag(primary_tag).draw()) click = .install;
        return click;
    }

    /// The person's own Git does not work: who brought it brings a newer one.
    fn drawFault(self: *GitCard, pane: *const ChatPane, fault: setup_git.Fault) ?Click {
        var click: ?Click = null;
        var buffer: [setup_git.max_words]u8 = undefined;
        agent_card.say(@src(), fault.words(&buffer, self.way, false, "press Look again"), .plain);
        const typed = if (self.way == .command) self.linuxCommand(pane) else "";
        if (typed.len > 0 and agent_card.commandToCopy(typed, copy_tag)) click = .copy;
        if (self.not_yet) agent_card.say(@src(), same_one_words, .plain);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), "Look again", .filled).tag(primary_tag).draw()) click = .look_again;
        return click;
    }

    fn drawInstalling(self: *GitCard) ?Click {
        const theme = ds.tokens.current;
        const one = self.install.?;
        var click: ?Click = null;
        var buffer: [160]u8 = undefined;
        agent_card.title("Installing Git");
        const progress = one.progress();
        dvui.progress(@src(), .{ .percent = progress.fraction() orelse 0 }, .{ .expand = .horizontal, .padding = dvui.Rect.all(0), .min_size_content = .{ .h = theme.space_sm } });
        agent_card.say(@src(), progress.words(&buffer), .plain);
        if (self.details) agent_card.drawOutput(one.process);
        dvui.refresh(null, @src(), null);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), "Cancel", .outlined).tag(cancel_tag).draw()) click = .cancel;
        if (layout.button(@src(), if (self.details) "Hide details" else "Details", .ghost).tag(details_tag).draw()) click = .details;
        return click;
    }

    fn drawApple() ?Click {
        var click: ?Click = null;
        agent_card.title("Installing Git");
        agent_card.say(@src(), "Apple's window is open: press Install there. This card notices when it is done, and you can go on meanwhile.", .plain);
        dvui.refresh(null, @src(), null);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), "Open it again", .outlined).tag(primary_tag).draw()) click = .install;
        if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).draw()) click = .cancel;
        return click;
    }

    fn drawBeginning() ?Click {
        const later = agent_card.titleAndLater("Git is here", later_tag);
        agent_card.say(@src(), chat_history_sheet.beginning_words, .plain);
        dvui.refresh(null, @src(), null);
        return if (later) .later else null;
    }

    fn drawNoHistory(pane: *const ChatPane) ?Click {
        var click: ?Click = null;
        if (agent_card.titleAndLater("Git is here", later_tag)) click = .later;
        agent_card.say(@src(), not_begun_words, .plain);
        agent_card.say(@src(), pane.history_start_problem, .weak);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        if (layout.button(@src(), "Try again", .filled).tag(primary_tag).draw()) click = .begin;
        return click;
    }

    fn drawTrouble(self: *GitCard, pane: *const ChatPane) ?Click {
        var click: ?Click = null;
        var about = setup_git.about;
        const process = if (self.install) |one| one.process else null;
        if (self.install) |one| one.tell(&about);
        if (pane.agent_card.computer) |*computer| about.proxy_by_script = computer.proxy_by_script;
        var buffer: [setup_trouble.max_sentence]u8 = undefined;
        if (agent_card.titleAndLater("Git is not ready yet", later_tag)) click = .later;
        if (self.refused_len > 0) {
            agent_card.say(@src(), setup_git.apple_refused, .plain);
            agent_card.say(@src(), self.refused[0..self.refused_len], .weak);
            var pair = agent_card.buttons(@src());
            defer pair.deinit();
            if (layout.button(@src(), "Look again", .filled).tag(primary_tag).draw()) click = .look_again;
            if (layout.button(@src(), "Open it again", .ghost).tag(window_tag).draw()) click = .install;
            return click;
        }
        agent_card.say(@src(), setup_trouble.sentence(&buffer, self.trouble.?, about), .plain);
        if (self.details) agent_card.drawOutput(process);
        var row = agent_card.buttons(@src());
        defer row.deinit();
        const again = self.trouble.?.next(about) == .look_again;
        if (layout.button(@src(), if (again) "Look again" else "Try again", .filled).tag(primary_tag).draw()) click = if (again) .look_again else .install;
        if (process != null and layout.button(@src(), if (self.details) "Hide details" else "Details", .ghost).tag(details_tag).draw()) click = .details;
        return click;
    }
};

test {
    _ = @import("git_card_tests.zig");
}
