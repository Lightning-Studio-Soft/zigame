//! **A turn ends once Blender is done with it** (docs/ASSETS.md → "Side by
//! side"). The agent's stages run beside its other calls
//! (`ops/blender_background.zig`), so it may say it is done while its last
//! model is still being made. The turn's checkpoint is taken when the chat
//! folds the turn's result: that event, and what the agent sent after it, is
//! kept here until the models are in the project. The turn is still running
//! for the person meanwhile: the card says what Blender does, Stop ends it.
const std = @import("std");
const agent_api = @import("../agent/api.zig");
const AgentSession = @import("agent_session.zig").AgentSession;

const Allocator = std.mem.Allocator;
const Event = agent_api.Event;

pub const TurnEnd = struct {
    /// The agent's last lot of events, and how many of them the chat has taken.
    events: []Event = &.{},
    taken: usize = 0,

    /// What the chat folds this frame: the next lot once the one before is
    /// taken, up to a turn's result while `blender_works`. Valid until the next call.
    pub fn take(self: *TurnEnd, agent: *AgentSession, allocator: Allocator, blender_works: bool) agent_api.Error![]Event {
        if (self.taken == self.events.len) {
            self.free(agent, allocator);
            self.events = try agent.poll(allocator);
        }
        const from = self.taken;
        self.taken = self.events.len;
        if (blender_works) for (self.events[from..], from..) |*event, index| if (event.* == .result) {
            self.taken = index;
            break;
        };
        return self.events[from..self.taken];
    }

    /// The agent has ended its turn, and the chat has not: Blender works.
    pub fn waits(self: *const TurnEnd) bool {
        return self.taken < self.events.len;
    }

    pub fn free(self: *TurnEnd, agent: *AgentSession, allocator: Allocator) void {
        if (self.events.len > 0) agent.freeEvents(allocator, self.events);
        self.* = .{};
    }
};
