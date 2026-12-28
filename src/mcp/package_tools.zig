//! The MCP tools for packages and project tools: listing, adding, updating and removing
//! packages; listing and calling a project's own tools, behind the person's allow: the handlers
//! `tools.call` dispatches to (`callTool`'s switch), each one op through `ctx.ops` and its answer
//! as the tool result's text. Split out of `tools.zig`, which re-exports the public writers other
//! doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const shell_word = @import("../util/shell_word.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeSentence = tool_args.writeSentence;
const writeErrorText = tool_args.writeErrorText;
const describeOpsError = tools.describeOpsError;
const parseDecision = tools.parseDecision;
const read_only_turn_refusal = tools.read_only_turn_refusal;

// ─── Packages (docs/PROJECT_FORMAT.md -> "Packages") ────────────────────

/// One line per `api.PackageError`: what it means and what to do. The op's
/// own words (git's, a `package.json`'s, the files that use it) follow it.
pub fn describePackageError(err: api.PackageError) []const u8 {
    return switch (err) {
        error.PackageExists => "PackageExists: that package is already in the project (update_package fetches a newer revision)",
        error.InvalidPackageReference => "InvalidPackageReference: the URL or the revision is not one the engine hands git",
        error.FetchFailed => "FetchFailed: git could not fetch it",
        error.NotAPackage => "NotAPackage: what was fetched has no valid package.json (name, version, description) at its root",
        error.PackageRenamed => "PackageRenamed: that revision is a different package",
        error.PackageInUse => "PackageInUse: scenes, screens or prefabs still name its files (remove with force to delete it anyway)",
        error.PackageTooLarge => "PackageTooLarge: more files than a package may hold, or one too large",
        error.EnvInTheWay => "EnvInTheWay: somebody's .env is in its folder and would be gone with it; the person has to move it away first",
        error.PlayInProgress => "PlayInProgress: the scene is playing and a package's scripts may be running; stop first",
        else => |narrow| describeOpsError(@errorCast(narrow)),
    };
}

fn writePackageError(ctx: Context, out: *Stringify, err: api.PackageError, failure: *const api.PackageFailure) CallError!void {
    const text = if (failure.message().len > 0)
        try std.fmt.allocPrint(ctx.arena, "{s}. {s}", .{ describePackageError(err), failure.message() })
    else
        describePackageError(err);
    try writeErrorText(out, text);
}

/// The `list_packages` tool.
pub fn listPackages(ctx: Context, out: *Stringify) CallError!void {
    const listed = ctx.ops.listPackages(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer, .options = .{ .whitespace = .indent_2 } };
    try writePackageListJson(&json, listed);
    try writeTextResult(out, document.written());
}

/// `list_packages`' answer as JSON (the CLI's `--json` writes the same).
pub fn writePackageListJson(json: *Stringify, listed: api.PackageList) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("packages");
    try json.beginArray();
    for (listed.packages) |package| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(package.name);
        try json.objectField("state");
        try json.write(@tagName(package.state));
        try json.objectField("version");
        try json.write(package.version);
        try json.objectField("description");
        try json.write(package.description);
        try json.objectField("url");
        try json.write(package.url);
        try json.objectField("rev");
        try json.write(package.rev);
        try json.objectField("hash");
        try json.write(package.hash);
        try json.objectField("scripts");
        try json.write(package.scripts);
        try json.objectField("prefabs");
        try json.write(package.prefabs);
        if (package.problem.len > 0) {
            try json.objectField("problem");
            try json.write(package.problem);
        }
        try json.endObject();
    }
    try json.endArray();
    if (listed.skipped.len > 0) {
        try json.objectField("skipped");
        try json.write(listed.skipped);
    }
    try json.endObject();
}

/// The one sentence an add, an update or a removal answers with.
fn writePackageChange(ctx: Context, out: *Stringify, verb: []const u8, change: api.PackageChange) CallError!void {
    const rev_short = change.rev[0..@min(change.rev.len, 12)];
    const behaviours = if (change.scripts.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " Behaviours (a Script component's path): {s}.", .{try std.mem.join(ctx.arena, ", ", change.scripts)});
    const edits = try change.editsText(ctx.arena);
    const edited = if (edits.len > 0) try std.fmt.allocPrint(ctx.arena, " Its files had been edited by hand; {s}.", .{edits}) else "";
    const uses = if (change.used_by.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " Still named by: {s}.", .{try std.mem.join(ctx.arena, ", ", change.used_by)});
    const commit_text = if (change.commit.len > 0)
        try std.fmt.allocPrint(ctx.arena, " Checkpoint {s} ({d} file(s)); Undo reverts it.", .{ change.commit[0..@min(change.commit.len, 7)], change.files_changed })
    else if (change.checkpoint_error) |failure|
        try std.fmt.allocPrint(ctx.arena, " The checkpoint failed: {s}.", .{describeOpsError(failure)})
    else
        " Nothing to commit.";
    if (std.mem.eql(u8, verb, "Removed")) {
        return writeSentence(ctx, out, "Removed {s}: packages/{s}/ and its project.json entry are gone.{s}{s}{s}", .{ change.name, change.name, edited, uses, commit_text });
    }
    const was = if (change.previous_rev.len > 0) try std.fmt.allocPrint(ctx.arena, " (was {s})", .{change.previous_rev[0..@min(change.previous_rev.len, 12)]}) else "";
    try writeSentence(ctx, out, "{s} {s} {s} from {s} at {s}{s}: {d} file(s) in packages/{s}/, pinned to {s}.{s}{s}{s}", .{
        verb,       change.name, change.version, change.url, rev_short, was, change.files, change.name, change.hash,
        behaviours, edited,      commit_text,
    });
}

/// The `add_package` tool.
pub fn addPackage(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var failure: api.PackageFailure = .{};
    const change = ctx.ops.addPackage(ctx.arena, .{
        .url = try args.requiredString("url"),
        .rev = try args.optionalString("rev"),
        .failure = &failure,
    }) catch |err| return writePackageError(ctx, out, err, &failure);
    try writePackageChange(ctx, out, "Added", change);
}

/// The `update_package` tool.
pub fn updatePackage(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var failure: api.PackageFailure = .{};
    const change = ctx.ops.updatePackage(ctx.arena, .{
        .name = try args.requiredString("name"),
        .rev = try args.optionalString("rev"),
        .failure = &failure,
    }) catch |err| return writePackageError(ctx, out, err, &failure);
    try writePackageChange(ctx, out, "Updated", change);
}

/// The `remove_package` tool.
pub fn removePackage(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var failure: api.PackageFailure = .{};
    const change = ctx.ops.removePackage(ctx.arena, .{
        .name = try args.requiredString("name"),
        .force = (try args.optionalBool("force")) orelse false,
        .failure = &failure,
    }) catch |err| return writePackageError(ctx, out, err, &failure);
    try writePackageChange(ctx, out, "Removed", change);
}

// ─── Project tools (docs/PROJECT_FORMAT.md -> "Project tools") ──────────

/// The `list_project_tools` tool.
pub fn listProjectTools(ctx: Context, out: *Stringify) CallError!void {
    const listed = ctx.ops.listProjectTools(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer, .options = .{ .whitespace = .indent_2 } };
    try writeProjectToolsJson(&json, listed);
    try writeTextResult(out, document.written());
}

/// `list_project_tools`' answer as JSON (the CLI's `zigame tool <dir> ls --json` too).
pub fn writeProjectToolsJson(json: *Stringify, listed: api.ProjectToolList) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("tools");
    try json.beginArray();
    for (listed.tools) |tool| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(tool.name);
        try json.objectField("mcp_name");
        try json.print("\"{s}{s}\"", .{ api.project_tool_prefix, tool.name });
        try json.objectField("description");
        try json.write(tool.description);
        try json.objectField("file");
        try json.write(tool.file);
        try json.objectField("input_schema");
        try json.print("{s}", .{tool.input_schema});
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("problems");
    try json.beginArray();
    for (listed.problems) |problem| {
        try json.beginObject();
        try json.objectField("file");
        try json.write(problem.file);
        try json.objectField("message");
        try json.write(problem.message);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

/// `call_project_tool {name, arguments}`: the static door to a project tool.
pub fn callProjectToolByName(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    const inner = args.get("arguments");
    const map: ?std.json.ObjectMap = if (inner) |value| switch (value) {
        .object => |object| object,
        .null => null,
        else => return args.fail("argument \"arguments\" must be an object", .{}),
    } else null;
    const bare = if (std.mem.startsWith(u8, name, api.project_tool_prefix)) name[api.project_tool_prefix.len..] else name;
    const inner_args: Args = .{ .arena = args.arena, .map = map, .problem = args.problem };
    return callProjectTool(ctx, bare, inner_args, map, out, .{ .unknown_is_protocol_error = false });
}

/// How `callProjectTool` answers a name no project tool registered.
pub const ProjectCallOptions = struct {
    /// `project_<name>` that is not registered is an unknown TOOL (the
    /// protocol's answer); through `call_project_tool` it is the tool's error.
    unknown_is_protocol_error: bool,
};

/// Run one project tool on the agent's behalf (or the person's, `ctx.person`).
///
/// **The approval rule** (D32 as D33 amended it): a project tool is never
/// auto-approved. Every one is marked `requiresUserInteraction`, and none is in
/// the hosted CLI's allowlist (derived from `api.tools`), so the CLI asks
/// through `approve` first. On top of that the engine checks for itself: the
/// tool runs only on a pass the person's allow just left for this call, for
/// the digest of the file that registered it (`ProjectToolGrants`) — and when
/// the CLI did not ask (a rule it keeps, a terminal client), the engine asks
/// through the same bridge before the run, which the person's per-user store
/// answers when they always allow that tool at that digest. With no
/// interactive host (`zigame mcp`, the stub) an agent's call is refused; the
/// person's own doors — `zigame tool`, a `/tool` command — never ask.
pub fn callProjectTool(ctx: Context, bare: []const u8, args: Args, arguments: ?std.json.ObjectMap, out: *Stringify, options: ProjectCallOptions) CallError!void {
    const listed = ctx.ops.listProjectTools(ctx.arena) catch |err| return writeOpsError(out, err);
    const tool = listed.find(bare) orelse {
        // An untrusted project lists none (docs/PRIVACY.md -> "Trusting a
        // project"): say so in words, not as an unknown tool, so the agent
        // stops and tells the person instead of guessing names.
        if (listed.untrusted and listed.problems.len > 0) return writeErrorText(out, listed.problems[0].message);
        if (options.unknown_is_protocol_error) return error.UnknownTool;
        return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "NotFound: no project tool called \"{s}\" (list_project_tools lists them, with every tools/*.lua that failed to register one)", .{bare}));
    };
    // A read-only turn refuses every project tool: the engine cannot know
    // what a stranger's handler changes.
    if (ctx.gate) |gate| {
        if (gate.refuses(gate.ctx, "call_project_tool")) return writeErrorText(out, read_only_turn_refusal);
    }
    const arguments_json = if (arguments) |map| try Stringify.valueAlloc(ctx.arena, std.json.Value{ .object = map }, .{}) else "{}";
    if (!ctx.person) {
        if (try approvalRefusal(ctx, tool, arguments_json)) |why| return writeErrorText(out, why);
    }
    const result = ctx.ops.callProjectTool(ctx.arena, .{
        .name = tool.name,
        .arguments_json = arguments_json,
        .checkpoint = if (ctx.person) null else .agent_turn,
    }) catch |err| return writeOpsError(out, err);
    if (result.invalid_arguments) return args.fail("{s}", .{result.err});
    if (result.err.len > 0) return writeErrorText(out, result.err);
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, result.value_json);
    if (result.changed) {
        const note = if (result.commit.len > 0)
            try std.fmt.allocPrint(ctx.arena, "The call changed the world: checkpoint {s}; Undo reverts it.", .{result.commit[0..@min(result.commit.len, 7)]})
        else if (result.kept > 0)
            try std.fmt.allocPrint(ctx.arena, "The call changed the playing world: {d} change(s) the Keep card offers back at Stop.", .{result.kept})
        else if (result.checkpoint_error) |failure|
            try std.fmt.allocPrint(ctx.arena, "The call changed the world, but the checkpoint failed: {s}.", .{describeOpsError(failure)})
        else
            "The call changed the world.";
        try writeTextBlock(out, note);
    }
    try out.endArray();
    try out.endObject();
}

/// Null when the agent may run `tool` now; otherwise why not, in words. A
/// pass the CLI's own prompt left is used up here; without one the engine
/// asks through the bridge (answered from the person's store, or a card).
fn approvalRefusal(ctx: Context, tool: api.ProjectTool, arguments_json: []const u8) CallError!?[]const u8 {
    if (ctx.grants) |grants| {
        if (grants.take(ctx.io, tool.name, tool.digest)) return null;
    }
    const handler = ctx.approve orelse return try std.fmt.allocPrint(ctx.arena, "the project tool \"{s}\" needs the person's approval, and this host has no one to ask (open the project in the editor, or run it yourself: zigame tool . {f})", .{ tool.name, shell_word.ofProject(tool.name, "<tool>") });
    const prompt_name = try std.fmt.allocPrint(ctx.arena, "mcp__zigame__{s}{s}", .{ api.project_tool_prefix, tool.name });
    const key_tool = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ api.project_tool_prefix, tool.name });
    const reply = try handler.call(handler.ctx, ctx.arena, .{
        .tool_name = prompt_name,
        .input_json = arguments_json,
        .key = .{ .tool = key_tool, .digest = tool.digest },
    });
    const decision = parseDecision(ctx.arena, reply);
    if (decision.allowed) return null;
    return try std.fmt.allocPrint(ctx.arena, "the person did not allow the project tool \"{s}\"{s}{s}", .{ tool.name, if (decision.message.len > 0) ": " else "", decision.message });
}
