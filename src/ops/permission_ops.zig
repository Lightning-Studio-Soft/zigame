//! **What the person always allows and always denies, as ops** (docs/PRIVACY.md → "What you always allow"): the per-user store
//! `project/permissions.zig` keeps, seen and changed for the OPEN project —
//! its Always allowed and Always denied lists, every project's, and the switch
//! that skips every permission prompt. Doors, all the person's: Settings →
//! Permissions, `zigame permissions <dir> ls|add|deny|rm|reset|bypass` and the
//! chat's `/permissions`, `/allow_permission`, `/deny_permission`,
//! `/remove_permission`, `/reset_permissions`.
//!
//! **No agent reaches any of it.** Every op here is `api.forbidden_tool_names`
//! (never an MCP tool) and left out of the mailbox proxy, so no other thread
//! calls them. An "Always allow" is written by a click on the chat's approval
//! card (the editor's `AgentSession.answerPermission`, and `remember` below
//! for a `/` command's own confirmation card) or by the person's own Add.
const std = @import("std");
const api = @import("api.zig");
const permissions = @import("../project/permissions.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

/// `list_permissions` (the vtable entry).
pub fn opList(ctx: *anyopaque, allocator: Allocator) api.Error!api.PermissionList {
    return list(sessionOf(ctx), allocator);
}
/// `reset_permissions` (the vtable entry).
pub fn opReset(ctx: *anyopaque) api.Error!u32 {
    return reset(sessionOf(ctx));
}

/// `add_permission` (the vtable entry).
pub fn opAdd(ctx: *anyopaque, rule: api.PermissionRule) api.Error!api.PermissionAdded {
    return add(sessionOf(ctx), rule);
}
/// `remove_permission` (the vtable entry).
pub fn opRemove(ctx: *anyopaque, rule: api.PermissionRule) api.Error!bool {
    return remove(sessionOf(ctx), rule);
}
/// `set_permission_bypass` (the vtable entry).
pub fn opSetBypass(ctx: *anyopaque, on: bool) api.Error!api.BypassAnswer {
    return setBypass(sessionOf(ctx), on);
}

fn scopeOf(rule: api.PermissionRule) permissions.Scope {
    return if (rule.all_projects) .all_projects else .project;
}

/// **The person's Add**: Always allow or Always denied for `rule.tool`,
/// in the open project or every project. A project tool cannot be allowed
/// by hand (its answer is for its file at one digest: Always allow on its
/// card) but can be denied, at every digest.
pub fn add(session: *Session, rule: api.PermissionRule) api.Error!api.PermissionAdded {
    const file = fileOf(session, session.allocator) orelse return noFile("add_permission");
    defer session.allocator.free(file);
    const root = session.project.root;
    switch (rule.kind) {
        .allow => {
            const key = permissions.Key.of(rule.tool);
            if (!permissions.isRememberable(key) or permissions.isProjectTool(key.tool)) return .refused;
            var store = permissions.loadFile(session.allocator, session.io, file);
            const listed = blk: {
                defer store.deinit();
                for (store.toolsOf(if (rule.all_projects) "" else root)) |entry| {
                    if (std.mem.eql(u8, entry.tool, key.tool)) break :blk true;
                }
                break :blk false;
            };
            if (listed) return .already;
            if (!permissions.rememberIn(session.allocator, session.io, file, root, key, scopeOf(rule))) return error.IoFailed;
            return .added;
        },
        .deny => {
            if (!permissions.isDeniable(rule.tool)) return .refused;
            const added = permissions.denyIn(session.allocator, session.io, file, root, rule.tool, scopeOf(rule)) catch |err| switch (err) {
                error.NotRememberable => return .refused,
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.err("add_permission: {s} not written ({s})", .{ file, @errorName(err) });
                    return error.IoFailed;
                },
            };
            return if (added) .added else .already;
        },
    }
}

/// **Take `rule.tool` off the list `rule` names**, for the open
/// project or every project — either CLI's name for it, or the engine's: the
/// next prompt for it asks again. Whether it was there.
pub fn remove(session: *Session, rule: api.PermissionRule) api.Error!bool {
    const file = fileOf(session, session.allocator) orelse return noFile("remove_permission");
    defer session.allocator.free(file);
    const kind: permissions.Kind = switch (rule.kind) {
        .allow => .allow,
        .deny => .deny,
    };
    return permissions.forgetRule(session.allocator, session.io, file, session.project.root, rule.tool, kind, scopeOf(rule)) catch |err| {
        log.err("remove_permission: {s} not written ({s})", .{ file, @errorName(err) });
        return error.IoFailed;
    };
}

/// **Skip every permission prompt in the open project, or stop**.
/// Only a trusted project turns it on — an untrusted one answers
/// `.untrusted` and nothing is written; off always works. Kept in the
/// per-user store, never in the project.
pub fn setBypass(session: *Session, on: bool) api.Error!api.BypassAnswer {
    if (on and !session.trusted) return .untrusted;
    const file = fileOf(session, session.allocator) orelse return noFile("set_permission_bypass");
    defer session.allocator.free(file);
    permissions.setBypassIn(session.allocator, session.io, file, session.project.root, on) catch |err| {
        log.err("set_permission_bypass: {s} not written ({s})", .{ file, @errorName(err) });
        return error.IoFailed;
    };
    log.info("every permission prompt is {s} in {s}", .{ if (on) "SKIPPED" else "asked again", session.project.root });
    return if (on) .on else .off;
}

/// Whether the person's switch is on for the open project AND it is trusted
/// — what a `/` command's confirmation reads.
pub fn skipsPrompts(session: *Session) bool {
    if (!session.trusted) return false;
    const file = fileOf(session, session.allocator) orelse return false;
    defer session.allocator.free(file);
    return permissions.bypassIn(session.allocator, session.io, file, session.project.root);
}

/// Whether the person always denies `tool` in the open project.
pub fn alwaysDenies(session: *Session, tool: []const u8) bool {
    const file = fileOf(session, session.allocator) orelse return false;
    defer session.allocator.free(file);
    return permissions.deniesIn(session.allocator, session.io, file, session.project.root, tool);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The store this session reads and writes: `Session.permissions_file` (a
/// test's own file), else this user's (`permissions.filePath`, null in a test
/// build). Caller frees.
pub fn fileOf(session: *const Session, allocator: Allocator) ?[]u8 {
    if (session.permissions_file) |path| return allocator.dupe(u8, path) catch null;
    return permissions.filePath(allocator);
}

/// Every tool the person always allows in the open project, newest first,
/// and the file they live in ("" when this machine keeps none).
pub fn list(session: *Session, allocator: Allocator) api.Error!api.PermissionList {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    const file = fileOf(session, scratch) orelse return .{ .arena = arena, .file = "", .tools = &.{}, .trusted = session.trusted };
    var store = permissions.loadFile(allocator, session.io, file);
    defer store.deinit();
    const root = session.project.root;
    const here = store.toolsOf(root);
    const everywhere = store.toolsOf("");
    const tools = try scratch.alloc(api.AlwaysAllowed, here.len + everywhere.len);
    for (here, tools[0..here.len]) |entry, *tool| tool.* = try allowedOf(scratch, entry, false);
    for (everywhere, tools[here.len..]) |entry, *tool| tool.* = try allowedOf(scratch, entry, true);
    const denied_here = store.deniedOf(root);
    const denied_everywhere = store.deniedOf("");
    const denied = try scratch.alloc(api.AlwaysDenied, denied_here.len + denied_everywhere.len);
    for (denied_here, denied[0..denied_here.len]) |entry, *tool| tool.* = .{ .tool = try scratch.dupe(u8, entry.tool), .denied_at = entry.denied_at };
    for (denied_everywhere, denied[denied_here.len..]) |entry, *tool| tool.* = .{ .tool = try scratch.dupe(u8, entry.tool), .denied_at = entry.denied_at, .all_projects = true };
    return .{
        .arena = arena,
        .file = file,
        .tools = tools,
        .denied = denied,
        .bypass = store.bypass(root),
        .trusted = session.trusted,
    };
}

fn allowedOf(scratch: Allocator, entry: permissions.Entry, all_projects: bool) Allocator.Error!api.AlwaysAllowed {
    return .{
        .tool = try scratch.dupe(u8, entry.tool),
        .digest = try scratch.dupe(u8, entry.digest),
        .allowed_at = entry.allowed_at,
        .all_projects = all_projects,
    };
}

/// "Ask again for everything": forget every tool the open project always
/// allows. How many that was.
pub fn reset(session: *Session) api.Error!u32 {
    const file = fileOf(session, session.allocator) orelse return noFile("reset_permissions");
    defer session.allocator.free(file);
    const count = permissions.forgetAll(session.allocator, session.io, file, session.project.root) catch |err| {
        log.err("reset_permissions: {s} not written ({s})", .{ file, @errorName(err) });
        return error.IoFailed;
    };
    return @intCast(@min(count, std.math.maxInt(u32)));
}

fn noFile(op: []const u8) api.Error {
    log.err("{s}: this machine names no config directory (no APPDATA, XDG_CONFIG_HOME or HOME), so nothing is always allowed past a session", .{op});
    return error.NotSupported;
}

/// Whether the person always allows `key` in the open project — what a `/`
/// command's confirmation asks before it puts up its card (a project tool
/// only at its file's digest, like the agent's).
pub fn alwaysAllows(session: *Session, key: permissions.Key) bool {
    const file = fileOf(session, session.allocator) orelse return false;
    defer session.allocator.free(file);
    return permissions.allowsIn(session.allocator, session.io, file, session.project.root, key);
}

/// **Always allow on a `/` command's own confirmation card**: the person's
/// click, remembered like the agent's card's (D33 (4)) — this project stops
/// asking about that tool, for the person's command and the agent alike. Not
/// an op and not reachable from any thread but the frame loop's click.
/// Whether it was kept (never without a store file, never for a key
/// `permissions.isRememberable` refuses).
pub fn remember(session: *Session, key: permissions.Key) bool {
    const file = fileOf(session, session.allocator) orelse return false;
    defer session.allocator.free(file);
    return permissions.remember(session.allocator, session.io, file, session.project.root, key);
}

test {
    _ = @import("permission_ops_tests.zig");
}
