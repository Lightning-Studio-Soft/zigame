//! **The project tool ops** (docs/PROJECT_FORMAT.md → "Project tools"):
//! `list_project_tools` and `call_project_tool` over the
//! registrations `scripting/project_tools.zig` reads from `tools/*.lua`.
//!
//! This is where the rules live that make a project tool safe to hand an
//! agent, whichever door it comes through:
//!
//! - **It can never shadow the engine.** A registered name that is a built-in
//!   tool's (`spawn`, `checkpoint`) or an action only the person may take
//!   (`rollback`, `delete_scene`, every `api.forbidden_tool_names` entry) is
//!   refused with the reason, and the tool does not exist. Over MCP every
//!   project tool is `project_<name>`, and no built-in starts with `project_`
//!   (a test in `api.zig`), so the two name spaces cannot meet.
//! - **Its arguments are checked before its code runs**: the schema it
//!   declared (`tool_schema`), a keyword it could not enforce refused at
//!   registration.
//! - **A call that changes the world is kept like any other change**: while
//!   playing, each changed component is a play-mode edit the Keep card offers
//!   at Stop (`eval_ops.keep`); while stopped, the call is ONE checkpoint —
//!   `agent:` for the agent's call, `edit:` for a person's command.
//!
//! The person's approval of the agent's first call of each tool is the MCP
//! server's (`mcp/tools.zig`), because only it knows who is calling.
const std = @import("std");
const api = @import("api.zig");
const scripting = @import("../scripting/scripting.zig");
const world_changes = @import("world_changes.zig");
const eval_ops = @import("eval_ops.zig");
const Session = @import("ops.zig").Session;
const trust_ops = @import("trust_ops.zig");

const Allocator = std.mem.Allocator;
const project_tools = scripting.project_tools;
const tool_schema = scripting.tool_schema;
const log = @import("../util/log.zig").scoped(.ops);

/// `list_project_tools` (the vtable entry).
pub fn opList(ctx: *anyopaque, allocator: Allocator) api.Error!api.ProjectToolList {
    return list(sessionOf(ctx), allocator);
}
/// `call_project_tool` (the vtable entry).
pub fn opCall(ctx: *anyopaque, allocator: Allocator, request: api.CallProjectToolRequest) api.Error!api.ProjectToolResult {
    return call(sessionOf(ctx), allocator, request);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Why `name` may not be a project tool's, or null when it may. The rule is
/// the whole table of what the engine and the person own.
pub fn refusedName(name: []const u8) ?[]const u8 {
    // `zigame tool <dir> ls` lists the tools; a tool called `ls` could not be run.
    if (std.mem.eql(u8, name, "ls")) return "reserved: `zigame tool <dir> ls` is the list of tools";
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return "the name of a built-in tool: a project tool can never stand in for one of the engine's own";
    }
    for (api.forbidden_tool_names) |forbidden| {
        if (std.mem.eql(u8, forbidden, name)) return "the name of an action only the person may take: no tool, built-in or the project's, may have it";
    }
    return null;
}

/// A registration that passed every rule: its schema, parsed and rendered.
const Usable = struct {
    registration: *const project_tools.Registration,
    input_schema: []const u8,
};

/// Refresh the registrations and answer them, the refused ones as problems.
pub fn list(session: *Session, allocator: Allocator) api.Error!api.ProjectToolList {
    // A project the person has not trusted lists no tool — and its files are
    // not even read, since reading one runs its top level (docs/PRIVACY.md →
    // "Trusting a project").
    if (!session.trusted) return untrustedList(allocator);
    const scripts = session.scripts orelse return error.NotSupported;
    session.project_tools.refresh(scripts);
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const scratch = arena.allocator();
    var tools: std.ArrayList(api.ProjectTool) = .empty;
    var problems: std.ArrayList(api.ProjectToolProblem) = .empty;
    for (session.project_tools.problems.items) |problem| {
        try problems.append(scratch, .{ .file = try scratch.dupe(u8, problem.file), .message = try scratch.dupe(u8, problem.message) });
    }
    for (session.project_tools.registrations.items) |*registration| {
        var words: tool_schema.Words = .{};
        const usable = try check(scratch, registration, &words) orelse {
            try problems.append(scratch, .{ .file = try scratch.dupe(u8, registration.file), .message = try scratch.dupe(u8, words.message()) });
            continue;
        };
        try tools.append(scratch, .{
            .name = try scratch.dupe(u8, registration.name),
            .description = try scratch.dupe(u8, registration.description),
            .input_schema = usable.input_schema,
            .file = try scratch.dupe(u8, registration.file),
            .digest = registration.digest,
        });
    }
    return .{ .arena = arena, .tools = try tools.toOwnedSlice(scratch), .problems = try problems.toOwnedSlice(scratch) };
}

/// `list_project_tools` in an untrusted Session: no tool, one problem saying
/// why (`trust_ops.untrusted_tools_sentence`).
fn untrustedList(allocator: Allocator) api.Error!api.ProjectToolList {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const problems = try arena.allocator().alloc(api.ProjectToolProblem, 1);
    problems[0] = .{ .file = trust_ops.tools_folder, .message = trust_ops.untrusted_tools_sentence };
    return .{ .arena = arena, .tools = &.{}, .problems = problems, .untrusted = true };
}

/// `call_project_tool` in an untrusted Session: nothing runs, and the answer
/// says why in words.
fn untrustedCall(allocator: Allocator) api.Error!api.ProjectToolResult {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    return .{ .arena = arena, .err = trust_ops.untrusted_tools_sentence };
}

/// The registration held to the rules: its name, its schema. Null with the
/// reason in `words` when it breaks one.
fn check(scratch: Allocator, registration: *const project_tools.Registration, words: *tool_schema.Words) error{OutOfMemory}!?Usable {
    if (refusedName(registration.name)) |why| {
        words.set("register_tool \"{s}\": {s}", .{ registration.name, why });
        return null;
    }
    const schema = try parseSchema(scratch, registration, words) orelse return null;
    return .{ .registration = registration, .input_schema = try tool_schema.render(scratch, schema.value) };
}

const ParsedSchema = struct { value: ?std.json.Value };

fn parseSchema(scratch: Allocator, registration: *const project_tools.Registration, words: *tool_schema.Words) error{OutOfMemory}!?ParsedSchema {
    if (registration.schema_json.len == 0) return .{ .value = null };
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, registration.schema_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            words.set("register_tool \"{s}\": the schema is not valid JSON", .{registration.name});
            return null;
        },
    };
    var why: tool_schema.Words = .{};
    if (!tool_schema.check(value, &why)) {
        words.set("register_tool \"{s}\": {s}", .{ registration.name, why.message() });
        return null;
    }
    return .{ .value = value };
}

/// Run one project tool: check the arguments, call the handler, keep what it
/// changed.
pub fn call(session: *Session, allocator: Allocator, request: api.CallProjectToolRequest) api.Error!api.ProjectToolResult {
    if (!session.trusted) return untrustedCall(allocator);
    const scripts = session.scripts orelse return error.NotSupported;
    session.project_tools.refresh(scripts);
    const bare = if (std.mem.startsWith(u8, request.name, api.project_tool_prefix)) request.name[api.project_tool_prefix.len..] else request.name;
    const registration = session.project_tools.find(bare) orelse {
        log.warn("call_project_tool: no project tool called \"{s}\" (tools/*.lua registers them; list_project_tools lists them)", .{bare});
        return error.NotFound;
    };

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const scratch = arena.allocator();
    var result: api.ProjectToolResult = .{ .arena = arena };

    var words: tool_schema.Words = .{};
    const usable = try check(scratch, registration, &words) orelse {
        // A refused registration is not a tool: it cannot be called either.
        log.warn("call_project_tool: {s}", .{words.message()});
        return error.NotFound;
    };
    const schema = (try parseSchema(scratch, usable.registration, &words)).?.value;
    const arguments = std.json.parseFromSliceLeaky(std.json.Value, scratch, if (request.arguments_json.len == 0) "{}" else request.arguments_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.invalid_arguments = true;
            result.err = "the arguments are not valid JSON";
            return result;
        },
    };
    if (!tool_schema.validate(schema, arguments, &words)) {
        result.invalid_arguments = true;
        result.err = try scratch.dupe(u8, words.message());
        return result;
    }

    // What the call changes is kept the way every other change is.
    const playing = session.play_state != .stopped;
    var snapshot: ?world_changes.Snapshot = if (playing) try world_changes.Snapshot.take(session.allocator, &session.world, &session.registry) else null;
    defer if (snapshot) |*taken| taken.deinit();
    const before = session.contentDigest();
    const outcome = try session.project_tools.call(scripts, registration, &arguments, scratch);
    switch (outcome) {
        .ok => |text| result.value_json = text,
        .failed => |text| result.err = text,
    }
    result.changed = session.contentDigest() != before;
    log.info("project tool {s}: {s}{s}", .{ registration.name, if (result.err.len > 0) "failed" else "answered", if (result.changed) ", changed the world" else "" });
    if (!result.changed) return result;
    if (snapshot) |*taken| {
        var changes = try taken.diff(session.allocator, &session.world, &session.registry);
        defer changes.deinit();
        result.kept = eval_ops.keep(session, changes.items);
        return result;
    }
    const kind = request.checkpoint orelse return result;
    var caption_buffer: [96]u8 = undefined;
    const caption = std.fmt.bufPrint(&caption_buffer, "project tool {s}", .{registration.name}) catch "project tool";
    const done = session.ops().checkpoint(scratch, .{ .summary = caption, .kind = kind }) catch |err| {
        result.checkpoint_error = err;
        return result;
    };
    result.commit = done.commit;
    result.files_changed = done.files_changed;
    return result;
}

test {
    _ = @import("project_tool_ops_tests.zig");
}
