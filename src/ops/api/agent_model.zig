//! `set_agent_model`'s request and answer: which model and reasoning effort
//! the project's agent CLI is started with (`ops/agent_model_ops.zig`).
const std = @import("std");
const api = @import("../api.zig");

/// What to choose. A field left null keeps what is chosen now; `"default"`
/// is the CLI's own (no flag at all). With both null it only reads.
pub const AgentModelRequest = struct {
    /// `claude`, `codex`, `gemini` or `antigravity`; null is the project's active one.
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

/// The choice as it stands after the call (null: the CLI's own).
pub const AgentModelChoice = struct {
    provider: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

/// A host with no project has no agent to choose for (the stub).
pub fn setAgentModelUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: AgentModelRequest) api.Error!AgentModelChoice {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
