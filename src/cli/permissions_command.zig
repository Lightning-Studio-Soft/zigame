//! **`zigame permissions <dir> ls [--json] | add|deny|rm <tool> [--all-projects]
//! | reset | bypass on|off`** — the command-line door to what decides whether
//! the agent asks in a project (docs/PRIVACY.md → "What you always
//! allow"): the permission ops, which no agent reaches.
//! Core tier on purpose, like `lua_command.zig`: `cli/commands.zig` opens the
//! session and hands its `api.Ops` here, so what a person sees on the terminal
//! is tested in the fast `zig build test`.
const std = @import("std");
const api = @import("../ops/api.zig");
const mcp_tools = @import("../mcp/tools.zig");
const permissions = @import("../project/permissions.zig");

const Writer = std.Io.Writer;

/// Done.
pub const exit_ok: u8 = 0;
/// Nothing to remove, or the op failed (the reason is printed).
pub const exit_failure: u8 = 1;

/// One tool for one list.
pub const Target = struct {
    tool: []const u8,
    /// The list every project shares.
    all_projects: bool = false,
};

/// What `zigame permissions` was asked.
pub const Action = union(enum) {
    ls: struct { json: bool = false },
    /// Take a tool off this project's lists, allow and deny alike.
    rm: []const u8,
    /// Take a tool off every project's lists (`rm --all-projects`).
    rm_all_projects: []const u8,
    reset,
    /// Always allow.
    add: Target,
    /// Always deny.
    deny: Target,
    /// Skip every permission prompt in this project, or stop.
    bypass: bool,
};

/// **What skipping every prompt lets run without asking**: the
/// confirmation on the Permissions page and `bypass on` say the same words.
pub const bypass_warning = permissions.bypass_warning;

/// Run one action against the open project's session and print what it did.
pub fn run(arena: std.mem.Allocator, ops: api.Ops, action: Action, out: *Writer) !u8 {
    switch (action) {
        .ls => |options| {
            var listed = ops.listPermissions(arena) catch |err| return failed(out, err);
            defer listed.deinit();
            if (options.json) {
                var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
                try writeJson(&json, listed);
                try out.writeByte('\n');
                return exit_ok;
            }
            if (listed.file.len == 0) {
                try out.writeAll("This computer names no config folder, so nothing is always allowed past one editor session; every tool asks.\n");
                return exit_ok;
            }
            if (listed.bypass and listed.trusted) {
                try out.writeAll("Every permission prompt is SKIPPED in this project (`zigame permissions <dir> bypass off` asks again).\n");
            } else if (listed.bypass) {
                try out.writeAll("Every permission prompt would be skipped in this project, but it is not trusted on this computer, so every prompt asks.\n");
            } else {
                try out.writeAll("Every permission prompt is asked, except what is listed here.\n");
            }
            if (listed.tools.len == 0) {
                try out.print("Nothing is always allowed in this project: every tool the agent asks about asks you. (Always allow on the chat's approval card adds one; they are kept in {s}.)\n", .{listed.file});
            } else {
                try out.print("Always allowed (kept for you in {s}):\n", .{listed.file});
                for (listed.tools) |tool| {
                    var when_buffer: [32]u8 = undefined;
                    try out.print("  {s}  {s}  {s}", .{ tool.tool, if (tool.all_projects) "every project" else "this project", when(&when_buffer, tool.allowed_at) });
                    if (tool.digest.len > 0) try out.print("  (as its tools file was then: {s})", .{tool.digest});
                    try out.writeByte('\n');
                }
            }
            if (listed.denied.len > 0) {
                try out.writeAll("Always denied (refused without a card; a deny wins over an allow):\n");
                for (listed.denied) |tool| {
                    var when_buffer: [32]u8 = undefined;
                    try out.print("  {s}  {s}  {s}\n", .{ tool.tool, if (tool.all_projects) "every project" else "this project", when(&when_buffer, tool.denied_at) });
                }
            }
            try out.writeAll("`zigame permissions <dir> add|deny|rm <tool> [--all-projects]` changes a list; `reset` forgets everything this project always allows.\n");
            return exit_ok;
        },
        .rm, .rm_all_projects => |tool| {
            const all_projects = action == .rm_all_projects;
            const allowed = ops.removePermission(.{ .tool = tool, .all_projects = all_projects }) catch |err| return failed(out, err);
            const denied = ops.removePermission(.{ .tool = tool, .kind = .deny, .all_projects = all_projects }) catch |err| return failed(out, err);
            if (!allowed and !denied) {
                try out.print("zigame: {s} was neither always allowed nor always denied {s} (`zigame permissions <dir> ls` lists what is)\n", .{ tool, if (all_projects) "in every project" else "in this project" });
                return exit_failure;
            }
            try out.print("{s} asks again, from its next call.\n", .{tool});
            return exit_ok;
        },
        .reset => {
            const count = ops.resetPermissions() catch |err| return failed(out, err);
            if (count == 0) {
                try out.writeAll("Nothing was always allowed in this project; every tool already asks.\n");
            } else {
                try out.print("{d} tool{s} ask again, from their next call.\n", .{ count, if (count == 1) "" else "s" });
            }
            return exit_ok;
        },
        .add, .deny => |target| {
            const kind: api.PermissionKind = if (action == .add) .allow else .deny;
            const where = if (target.all_projects) "every project" else "this project";
            const added = ops.addPermission(.{ .tool = target.tool, .kind = kind, .all_projects = target.all_projects }) catch |err| return failed(out, err);
            const name = permissions.toolKey(target.tool);
            switch (added) {
                .refused => {
                    if (!permissions.isDeniable(target.tool)) {
                        try out.print("zigame: {s} always asks: the plan card and a question are yours to answer each time, and the approval bridge is never on a list.\n", .{name});
                    } else if (permissions.isProjectTool(name)) {
                        try out.print("zigame: a project tool is allowed for its tools file as it is now: press Always allow on its card (it can be denied by name: `deny {s}`).\n", .{name});
                    } else {
                        try out.print("zigame: \"{s}\" is not a tool name.\n", .{target.tool});
                    }
                    return exit_failure;
                },
                .already, .added => {},
            }
            if (kind == .allow) {
                try out.print("{s} is always allowed in {s}: the agent runs it without asking.\n", .{ name, where });
            } else {
                try out.print("{s} is always denied in {s}: the agent is refused it without a card, and told why.\n", .{ name, where });
            }
            return exit_ok;
        },
        .bypass => |on| {
            const answer = ops.setPermissionBypass(on) catch |err| return failed(out, err);
            switch (answer) {
                .untrusted => {
                    try out.writeAll("zigame: this project is not trusted on this computer, so prompts cannot be skipped in it: trust it first (`zigame trust add <dir>`, or --trust).\n");
                    return exit_failure;
                },
                .on => try out.print("Every permission prompt is skipped in this project from the agent's next start. {s} `zigame permissions <dir> bypass off` asks again.\n", .{bypass_warning}),
                .off => try out.writeAll("Every permission prompt asks again in this project, from the agent's next start.\n"),
            }
            return exit_ok;
        },
    }
}

fn failed(out: *Writer, err: api.Error) !u8 {
    try out.print("zigame: {s}\n", .{mcp_tools.describeOpsError(err)});
    return exit_failure;
}

/// The list as `--json` prints it: `{"file": …, "bypass": …, "trusted": …,
/// "tools": [{"tool", "digest", "allowed_at", "all_projects"}], "denied":
/// [{"tool", "denied_at", "all_projects"}]}`.
pub fn writeJson(json: *std.json.Stringify, listed: api.PermissionList) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("file");
    try json.write(listed.file);
    try json.objectField("bypass");
    try json.write(listed.bypass);
    try json.objectField("trusted");
    try json.write(listed.trusted);
    try json.objectField("tools");
    try json.beginArray();
    for (listed.tools) |tool| {
        try json.beginObject();
        try json.objectField("tool");
        try json.write(tool.tool);
        if (tool.digest.len > 0) {
            try json.objectField("digest");
            try json.write(tool.digest);
        }
        try json.objectField("allowed_at");
        try json.write(tool.allowed_at);
        try json.objectField("all_projects");
        try json.write(tool.all_projects);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("denied");
    try json.beginArray();
    for (listed.denied) |tool| {
        try json.beginObject();
        try json.objectField("tool");
        try json.write(tool.tool);
        try json.objectField("denied_at");
        try json.write(tool.denied_at);
        try json.objectField("all_projects");
        try json.write(tool.all_projects);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// `allowed_at` as `2026-09-27 14:05 UTC`, or "at an unknown time".
pub fn when(buffer: []u8, allowed_at: i64) []const u8 {
    if (allowed_at <= 0) return "at an unknown time";
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(allowed_at) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
    }) catch "";
}

test {
    _ = @import("permissions_command_tests.zig");
}
