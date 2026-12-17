//! **What Settings → Permissions' Add offers**: every tool whose card
//! can be answered for good — the CLIs' own that still ask (the shell and the
//! web) and every engine tool that asks — derived, not hand-written, so a new
//! engine tool that asks is offered by construction. A name not here can still
//! be typed (a project tool, a CLI's tool this list does not know).
//!
//! Never offered: the bridge itself and what always asks whatever the lists
//! say (`permissions.never_remembered`: the plan card, the agent's questions;
//! `permissions.asked_every_time`: updating zigame and going back).
const std = @import("std");
const ops_api = @import("../ops/api.zig");
const agent_api = @import("../agent/api.zig");
const permissions = @import("../project/permissions.zig");

/// The CLIs' own tools that still ask;
/// Codex's shell reaches the same card as `Bash` through its hook.
pub const cli_tools = [_][]const u8{ "Bash", "WebFetch", "WebSearch" };

/// The catalog: the CLIs' own first, then the engine's in table order.
pub const tools = build();

fn engineAsks(name: []const u8) bool {
    if (std.mem.eql(u8, name, "approve")) return false;
    for (permissions.never_remembered) |never| {
        if (std.mem.eql(u8, never, name)) return false;
    }
    for (permissions.asked_every_time) |every_time| {
        if (std.mem.eql(u8, every_time, name)) return false;
    }
    // The person's own doors are never an agent's call.
    for (ops_api.forbidden_tool_names) |forbidden| {
        if (std.mem.eql(u8, forbidden, name)) return false;
    }
    for (agent_api.engine_tool_names) |silent| {
        if (std.mem.eql(u8, silent, name)) return false;
    }
    return true;
}

fn count() usize {
    @setEvalBranchQuota(200_000);
    var total: usize = cli_tools.len;
    for (ops_api.tools) |tool| {
        if (engineAsks(tool.name)) total += 1;
    }
    return total;
}

fn build() [count()][]const u8 {
    const holder = struct {
        const list: [count()][]const u8 = blk: {
            @setEvalBranchQuota(200_000);
            var out: [count()][]const u8 = undefined;
            for (cli_tools, 0..) |name, index| out[index] = name;
            var next: usize = cli_tools.len;
            for (ops_api.tools) |tool| {
                if (!engineAsks(tool.name)) continue;
                out[next] = tool.name;
                next += 1;
            }
            break :blk out;
        };
    };
    return holder.list;
}

test "the catalog holds what asks and nothing that never does" {
    const has = struct {
        fn in(name: []const u8) bool {
            for (tools) |tool| if (std.mem.eql(u8, tool, name)) return true;
            return false;
        }
    }.in;
    for ([_][]const u8{ "Bash", "WebFetch", "run_lua", "publish", "tripo_generate", "allow_game_network", "fetch_asset" }) |name| {
        try std.testing.expect(has(name));
    }
    for ([_][]const u8{ "approve", "ask_person", "get_entity", "spawn", "destroy", "list_permissions", "set_permission_bypass" }) |name| {
        try std.testing.expect(!has(name));
    }
}
