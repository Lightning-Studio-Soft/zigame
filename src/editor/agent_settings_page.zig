//! Settings → Coding agents: the person's accounts with each agent (`accounts_settings.zig`),
//! when the agent's CLI compacts its conversation, and the sign-in of the chat's own.
//!
//! The compaction limit is the person's, in `editor.json`, written at the
//! click. The CLI follows at its next start, and the shell restarts an idle
//! running one on its own conversation at once
//! (`AgentSession.followAutoCompact`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const accounts_settings = @import("accounts_settings.zig");
const rows = @import("settings_rows.zig");
const settings = @import("settings.zig");

pub const Provider = accounts_settings.Provider;

/// One button per `settings.agent_compact_choices`, in its order (200k, 300k,
/// 400k, Auto).
pub const agent_compact_tags = [_][]const u8{ "settings-compact-200k", "settings-compact-300k", "settings-compact-400k", "settings-compact-auto" };
/// Each choice's button text, in the same order.
pub const agent_compact_labels = [_][]const u8{ "200k", "300k", "400k", "Auto" };
/// "Sign in again…".
pub const sign_in_again_tag = "settings-agent-sign-in";

comptime {
    std.debug.assert(agent_compact_tags.len == settings.agent_compact_choices.len);
    std.debug.assert(agent_compact_labels.len == settings.agent_compact_choices.len);
}

pub const Outcome = union(enum) {
    none,
    /// The compaction choice, by its place in `agent_compact_choices`: already
    /// in `current`, still to be saved.
    compact: usize,
    /// The chat runs the CLI's own sign-in (`ChatPane.signInAgain`); the click
    /// only asks.
    sign_in_again,
    /// An account was added, changed or removed, already on disk: static words.
    accounts: []const u8,
    /// The chat brings its setup card for this agent (`ChatPane.setUpAgent`).
    set_up: Provider,
};

pub const Page = struct {
    scroll: dvui.ScrollInfo = .{},
    accounts: accounts_settings.Section = .{},

    /// `has_chat` false (the welcome screen) leaves out the sign-in and the setup, which
    /// are the chat's.
    pub fn draw(self: *Page, current: *settings.Settings, has_chat: bool, height: f32) Outcome {
        var outcome: Outcome = .none;
        const body = rows.body(@src(), &self.scroll, height, "agent.viewport");
        defer body.end();
        switch (self.accounts.draw(10, has_chat)) {
            .none => {},
            .changed => |words| outcome = .{ .accounts = words },
            .set_up => |provider| outcome = .{ .set_up = provider },
        }
        {
            var card = rows.card(@src(), 0, "Conversation");
            defer card.end();
            var line = card.row(@src(), .compact_at, .{ .control = .wide });
            defer line.end();
            for (settings.agent_compact_choices, 0..) |choice, index| {
                const chosen = std.meta.eql(current.agent_compact_tokens, choice);
                if (ds.button(@src(), agent_compact_labels[index]).tag(agent_compact_tags[index]).idExtra(index).variant(if (chosen) .filled else .outlined).size(.sm).draw() and !chosen) {
                    outcome = .{ .compact = index };
                }
            }
            if (outcome == .compact) current.agent_compact_tokens = settings.agent_compact_choices[outcome.compact];
        }
        if (has_chat) {
            var card = rows.card(@src(), 1, "In this project");
            defer card.end();
            var line = card.row(@src(), .sign_in_again, .{});
            defer line.end();
            if (ds.button(@src(), "Sign in again…").tag(sign_in_again_tag).variant(.outlined).size(.sm).draw()) outcome = .sign_in_again;
        }
        return outcome;
    }
};
