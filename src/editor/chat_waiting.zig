//! **Whether the chat waits for the person**: the one place that knows. An offer
//! over the composer (`tip_line.zig`) stays away meanwhile, what came with a
//! version (`whats_new.zig`) waits for its turn, and the tour's bubble keeps off
//! the conversation (`tour.zig`).
//!
//! **A new card cannot be forgotten.** What stands over the conversation is drawn
//! from `Standing` (`chat_transcript.drawMessages`), and each of them says here
//! whether it wants something; a new kind of message does not compile until
//! `conversation.Entry.waits` says the same of it.
const std = @import("std");
const chat_turbo = @import("chat_turbo.zig");
const update_notice = @import("update_notice.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;

/// The cards over the conversation, in the order they are drawn.
pub const Standing = enum {
    /// Whether this folder is trusted. Nothing of it runs before the answer, the
    /// agent included.
    trust,
    /// The first launch's one question, about new versions: after the trust card,
    /// never over it.
    versions,
    /// After an update, once: what came with it.
    news,
    /// An agent has to be installed, or signed in to.
    setup,
    /// Undo and the history need Git, and this computer has none.
    git,
    /// Set up Blender, when something asked for it.
    blender,
    /// A model on its way from Tripo: how far it is. It asks nothing.
    tripo,

    fn waits(self: Standing, pane: *const ChatPane) bool {
        return switch (self) {
            .trust => pane.trust_prompt != null,
            .versions => pane.update_question,
            .news => pane.news_card != .none,
            .setup => pane.setupCardShown(),
            .git => pane.git_card.open,
            .blender => pane.blender_card.open,
            .tripo => false,
        };
    }
};

/// Whether something over the conversation wants an answer: a card, or a line (a
/// newer zigame; Turbo mode, when nobody is there to read an offer).
pub fn standing(pane: *const ChatPane) bool {
    return standingBesides(pane, null);
}

/// The same, of everything but `own`: what a card there asks before it comes up.
pub fn standingBesides(pane: *const ChatPane, own: ?Standing) bool {
    for (std.enums.values(Standing)) |card| {
        if (card != own and card.waits(pane)) return true;
    }
    return update_notice.lineShown(pane) or chat_turbo.shown(pane);
}

/// Whether anything wants an answer, there or in the conversation.
pub fn waits(pane: *const ChatPane) bool {
    return standing(pane) or unanswered(pane);
}

/// Whether something in the conversation does: a question, an approval, a program
/// of the person's that runs. What stands before their last message was left
/// behind.
pub fn unanswered(pane: *const ChatPane) bool {
    const entries = pane.convo.entries.items;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (entries[index] == .user) return false;
        if (entries[index].waits()) return true;
    }
    return false;
}

test {
    _ = @import("chat_waiting_tests.zig");
}
