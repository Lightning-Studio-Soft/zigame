//! **Which model and reasoning effort the project's agent CLI starts with**
//! (docs/EDITOR.md → "Choosing the agent and model"): one op behind the
//! chat's picker, `zigame agent-model` and the `set_agent_model` tool. The
//! choice is saved per provider in `.zigame/agent-<provider>.json` (and in
//! `agent.json` while that provider is the active one) by
//! `agent.state_file.writeChoice`, the one writer; a running editor reads it
//! back and restarts an idle CLI on its own conversation with it.
//!
//! The tool asks the person first (`requires_user_interaction`): a model is
//! what a turn costs.
const std = @import("std");
const api = @import("api.zig");
const agent_api = @import("../agent/api.zig");
const state_file = @import("../agent/state_file.zig");
const Session = @import("ops.zig").Session;
const Allocator = std.mem.Allocator;

const log = @import("../util/log.zig").scoped(.ops);

/// The word that sets a field back to the CLI's own (no flag at all).
pub const default_word = "default";

/// Pick the model and/or effort; with neither, answer the current choice.
/// Strings in the answer are in `allocator`.
pub fn setAgentModel(session: *Session, allocator: Allocator, request: api.AgentModelRequest) api.Error!api.AgentModelChoice {
    const project = &session.project;
    const provider: agent_api.Provider = if (request.provider) |name|
        std.meta.stringToEnum(agent_api.Provider, name) orelse return error.InvalidField
    else
        state_file.activeProvider(session.allocator, project) orelse .claude;
    var current = state_file.readChoice(session.allocator, project, provider);
    defer current.deinit();
    if (request.model != null or request.effort != null) {
        const model = pick(request.model, current.model);
        const effort = pick(request.effort, current.effort);
        state_file.writeChoice(session.allocator, project, provider, model, effort) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidModel, error.InvalidEffort => return error.InvalidField,
            else => {
                log.warn("agent model choice not saved: {s}", .{@errorName(err)});
                return error.IoFailed;
            },
        };
    }
    var saved = state_file.readChoice(session.allocator, project, provider);
    defer saved.deinit();
    return .{
        .provider = @tagName(provider),
        .model = if (saved.model) |text| try allocator.dupe(u8, text) else null,
        .effort = if (saved.effort) |text| try allocator.dupe(u8, text) else null,
    };
}

/// A request's field against what is chosen now: null keeps it, `default`
/// (or nothing) clears it.
fn pick(asked: ?[]const u8, current: ?[]const u8) ?[]const u8 {
    const text = asked orelse return current;
    if (text.len == 0 or std.mem.eql(u8, text, default_word)) return null;
    return text;
}

/// The `setAgentModel` op: `Session.ops()` calls it through the vtable.
pub fn opSetAgentModel(ctx: *anyopaque, allocator: Allocator, request: api.AgentModelRequest) api.Error!api.AgentModelChoice {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return setAgentModel(session, allocator, request);
}

test {
    _ = @import("agent_model_ops_tests.zig");
}
