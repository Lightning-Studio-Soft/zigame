//! The MCP tools for the project's build: `check`, the agent guide, the art pipeline, native code,
//! the publish workflow and publishing: the handlers `tools.call` dispatches to (`callTool`'s
//! switch), each one op through `ctx.ops` and its answer as the tool result's text. Split out of
//! `tools.zig`, which re-exports the public writers other doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const agent_files = @import("../project/agent_files.zig");
const blender_json = @import("../ops/blender_json.zig");
const blender_scripts = @import("../blender/scripts.zig");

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

/// The `check` tool.
pub fn check(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.check(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("diagnostics");
    try json.beginArray();
    for (result.diagnostics) |diagnostic| {
        try json.beginObject();
        try json.objectField("severity");
        try json.write(@tagName(diagnostic.severity));
        try json.objectField("message");
        try json.write(diagnostic.message);
        try json.objectField("path");
        try json.write(diagnostic.path);
        try json.objectField("line");
        try json.write(diagnostic.line);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `write_agent_files`: the guide regenerated from this engine's descriptions,
/// answered as JSON the model can quote (what it was, what it is now).
pub fn writeAgentFiles(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.writeAgentFiles() catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("before");
    try json.write(@tagName(result.before));
    try json.objectField("files");
    try json.write(agent_files.written_files);
    try json.objectField("port");
    try json.write(result.port);
    try json.objectField("engine");
    try json.write(agent_files.engine_version);
    try json.objectField("digest");
    var hex: [16]u8 = undefined;
    try json.write(agent_files.digestHex(&hex, result.digest));
    try json.objectField("guide_bytes");
    try json.write(result.guide_bytes);
    try json.objectField("kept_bytes");
    try json.write(result.kept_bytes);
    try json.endObject();
    try writeTextResult(out, document.written());
}

// ─── The art pipeline (docs/ASSETS.md → "The art pipeline") ─────────────
//
// A refusal (no Blender, an untrusted project, a file outside art/) is the
// op's ANSWER with `refused` set: here it becomes an `isError` text block, so
// the model reads why and the chat opens the setup card on the sentence
// (`blender_ops.not_set_up_sentence`).

/// The `blender_status` tool; with `job`, that job alone and whole.
pub fn blenderStatus(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const job: u32 = @intCast(@min((try args.optionalU64("job")) orelse 0, std.math.maxInt(u32)));
    var status = ctx.ops.blenderStatusWith(ctx.arena, .{
        .wait = (try args.optionalBool("wait")) orelse false,
        .job = job,
    }) catch |err| return writeOpsError(out, err);
    defer status.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    if (job == 0) {
        try blender_json.writeStatus(&json, &status);
    } else if (status.jobs.len > 0) {
        try blender_json.writeJob(&json, &status.jobs[0], true);
    } else return args.fail("no Blender job {d}: blender_status without job lists the last ones", .{job});
    try writeTextResult(out, document.written());
}

/// The `blender_run` tool.
pub fn blenderRun(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const file = try args.requiredString("file");
    var stage: []const u8 = (try args.optionalString("stage")) orelse "";
    if (stage.len > 0 and blender_scripts.stage(stage) == null) {
        var names: [512]u8 = undefined;
        return args.fail("argument \"stage\" must be one of {s}", .{blender_scripts.stageNames(&names)});
    }
    if (stage.len == 0) stage = "";
    var result = ctx.ops.blenderRun(ctx.arena, .{
        .file = file,
        .script = (try args.optionalString("script")) orelse "",
        .stage = stage,
        .params_json = (try args.optionalObjectJson("params")) orelse "{}",
        .save = (try args.optionalBool("save")) orelse true,
        .background = (try args.optionalBool("background")) orelse false,
        .wait = (try args.optionalBool("wait")) orelse true,
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeRun(&json, &result);
    if (result.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    if (!result.ok) return writeErrorText(out, document.written());
    try writeTextResult(out, document.written());
}

/// The `blender_stage` tool: `blender_run`'s op with a shipped stage and no
/// script, always headless — only the engine's own script runs, so the tool
/// is approved without asking (`agent/api.zig` → `auto_approved_mutators`).
/// Unlike that one it answers at the start unless told to wait: a CLI makes its
/// calls one after another, and eight models would take as long as eight. A
/// stage that is run for what it answers waits by itself (`Named.answers`).
pub fn blenderStage(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const stage = try args.requiredString("stage");
    const file = try args.requiredString("file");
    const shipped = blender_scripts.stage(stage) orelse {
        var names: [512]u8 = undefined;
        return args.fail("argument \"stage\" must be one of {s}", .{blender_scripts.stageNames(&names)});
    };
    var result = ctx.ops.blenderRun(ctx.arena, .{
        .file = file,
        .stage = stage,
        .params_json = (try args.optionalObjectJson("params")) orelse "{}",
        .background = true,
        .wait = (try args.optionalBool("wait")) orelse shipped.answers,
        .spawn_json = (try args.optionalJson("spawn")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeRun(&json, &result);
    if (result.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    if (!result.ok) return writeErrorText(out, document.written());
    try writeTextResult(out, document.written());
}

/// The `blender_stages` tool.
pub fn blenderStages(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.blenderStages(ctx.arena, .{
        .stage = (try args.optionalString("stage")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    if (result.refused.len > 0) return writeErrorText(out, result.refused);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeStages(&json, &result);
    try writeTextResult(out, document.written());
}

/// The `blender_render` tool.
pub fn blenderRender(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const file = try args.requiredString("file");
    var result = ctx.ops.blenderRender(ctx.arena, .{
        .file = file,
        .views = (try args.optionalStringArray("views")) orelse &.{},
        .turntable_frames = @intCast(@min((try args.optionalU64("turntable_frames")) orelse 8, std.math.maxInt(u32))),
        .width = @intCast(@min((try args.optionalU64("width")) orelse 512, std.math.maxInt(u32))),
        .height = @intCast(@min((try args.optionalU64("height")) orelse 512, std.math.maxInt(u32))),
        .object = (try args.optionalString("object")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeRender(&json, &result);
    if (result.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    if (!result.ok) return writeErrorText(out, document.written());
    try writeTextResult(out, document.written());
}

/// The `blender_export` tool.
pub fn blenderExport(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const file = try args.requiredString("file");
    var result = ctx.ops.blenderExport(ctx.arena, .{
        .file = file,
        .to = (try args.optionalString("to")) orelse "",
        .object = (try args.optionalString("object")) orelse "",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeExport(&json, &result);
    if (result.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    if (!result.ok) return writeErrorText(out, document.written());
    try writeTextResult(out, document.written());
}

/// The `art_check_mesh`, `art_check_rig` and `art_check_animation` tools.
pub fn artCheck(ctx: Context, args: Args, out: *Stringify, kind: api.ArtCheckKind) CallError!void {
    const file = try args.requiredString("file");
    var result = ctx.ops.artCheck(ctx.arena, kind, .{
        .file = file,
        .object = (try args.optionalString("object")) orelse "",
        .triangle_budget = @intCast(@min((try args.optionalU64("triangle_budget")) orelse 20000, std.math.maxInt(u32))),
        .render_poses = (try args.optionalBool("render_poses")) orelse true,
        .params_json = (try args.optionalObjectJson("params")) orelse "{}",
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try blender_json.writeCheck(&json, &result);
    // A refusal is an error; a check that ran and found problems is an
    // ANSWER (ok:false with the findings), which the model acts on.
    if (result.refused.len > 0) return writeErrorText(out, try std.fmt.allocPrint(ctx.arena, "{s}\n{s}", .{ result.refused, document.written() }));
    try writeTextResult(out, document.written());
}

/// `build_native`: the build's answer as JSON the model can act on --
/// what the library registers and runs, and every `path:line` error.
pub fn buildNative(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const force = (try args.optionalBool("force")) orelse false;
    const result = ctx.ops.buildNative(ctx.arena, .{ .force = force }) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("present");
    try json.write(result.present);
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("compiled");
    try json.write(result.compiled);
    try json.objectField("reloaded");
    try json.write(result.reloaded);
    try json.objectField("library");
    try json.write(result.library);
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.objectField("components");
    try json.beginArray();
    for (result.components) |component| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(component.name);
        try json.objectField("fields");
        try json.write(component.fields);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("systems");
    try json.write(result.systems);
    try json.objectField("diagnostics");
    try json.beginArray();
    for (result.diagnostics) |diagnostic| {
        try json.beginObject();
        try json.objectField("severity");
        try json.write(@tagName(diagnostic.severity));
        try json.objectField("message");
        try json.write(diagnostic.message);
        try json.objectField("path");
        try json.write(diagnostic.path);
        try json.objectField("line");
        try json.write(diagnostic.line);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("fault");
    try json.write(result.fault);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// "Publish from GitHub", as a tool. It never passes `force`: a
/// workflow a person wrote at that path is theirs, and the refusal says to ask.
pub fn writePublishWorkflow(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const targets = (try args.optionalStringArray("targets")) orelse &.{};
    const sign = (try args.optionalBool("sign")) orelse false;
    const result = ctx.ops.writePublishWorkflow(ctx.arena, .{ .targets = targets, .sign = sign }) catch |err| {
        const why: []const u8 = switch (err) {
            error.NotSupported => "NotSupported: this engine pins no zigame runtime for that platform (or, today, for any): an engine release has to publish them before GitHub can build with them. The engine's log names which.",
            error.InvalidField => "InvalidField: a platform name is not windows-x86_64, linux-x86_64 or macos-aarch64 -- or .github/workflows/zigame-publish.yml is a workflow the person wrote, which stays theirs: ask before replacing it (they can run `zigame publish-workflow . --force`).",
            error.PlayInProgress => "PlayInProgress: stop the scene first (the checkpoint saves the open scene).",
            else => describeOpsError(err),
        };
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try writeTextBlock(out, why);
        try out.endArray();
        try out.objectField("isError");
        try out.write(true);
        try out.endObject();
        return;
    };
    const targets_text = try std.mem.join(ctx.arena, ", ", result.targets);
    const skipped_text = if (result.skipped.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " Not built (no runtime pinned): {s}.", .{try std.mem.join(ctx.arena, ", ", result.skipped)});
    const commit_text = if (result.commit.len > 0)
        try std.fmt.allocPrint(ctx.arena, " Checkpoint {s}.", .{result.commit[0..@min(result.commit.len, 7)]})
    else if (result.checkpoint_error) |failure|
        try std.fmt.allocPrint(ctx.arena, " The checkpoint failed: {s}.", .{describeOpsError(failure)})
    else
        " Nothing changed.";
    // With `sign`, the secrets it reads: the person sets each with the GitHub
    // CLI themselves. The agent names them and never asks for a value.
    const secrets_text = if (result.secrets.len == 0) "" else try std.fmt.allocPrint(ctx.arena, " It signs from repository secrets the person must set themselves, once, with `gh secret set <NAME>` (docs/PACKAGING.md -> \"Signing on GitHub\" has the base64 line for the certificate files): {s}. Tell them to run those; never ask for or handle a secret's value.", .{try std.mem.join(ctx.arena, ", ", result.secrets)});
    try writeSentence(ctx, out, "{s} {s}: on every v* tag pushed to GitHub it builds {s} and attaches the results to the tag's release.{s}{s}{s} Publishing is the person's: they push the tag.", .{
        if (result.created) "Wrote" else "Rewrote",
        result.path,
        targets_text,
        skipped_text,
        commit_text,
        secrets_text,
    });
}

// ─── Publishing ────────────────────────────────────────────────────────
//
// The build is the agent's (it asks first: `requires_user_interaction`); the
// upload is not a tool at all (`api.forbidden_tool_names`).

/// The `get_publish_settings` tool.
pub fn getPublishSettings(ctx: Context, out: *Stringify) CallError!void {
    const json = ctx.ops.getPublishSettings(ctx.arena) catch |err| return writeOpsError(out, err);
    try writeTextResult(out, json);
}

/// The `set_publish_settings` tool.
pub fn setPublishSettings(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const value = args.get("settings") orelse return args.fail("set_publish_settings needs a settings object", .{});
    if (value != .object) return args.fail("argument \"settings\" must be an object", .{});
    const json = try Stringify.valueAlloc(ctx.arena, value, .{});
    ctx.ops.setPublishSettings(json) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Publish settings saved to project.json.", .{});
}

/// `bump` and `version` as a `PublishRequest`.
fn publishRequest(args: Args) CallError!api.PublishRequest {
    var request: api.PublishRequest = .{};
    if (try args.optionalString("bump")) |word| {
        request.bump = std.meta.stringToEnum(api.PublishBump, word) orelse return args.fail("argument \"bump\" must be none, patch, minor or major", .{});
    }
    request.version = try args.optionalString("version");
    return request;
}

fn writePublishError(out: *Stringify, err: api.PublishError) Stringify.Error!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, @import("../ops/publish_json.zig").describeError(err));
    try out.endArray();
    try out.objectField("isError");
    try out.write(true);
    try out.endObject();
}

/// The `plan_publish` tool.
pub fn planPublish(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request = try publishRequest(args);
    var plan = ctx.ops.planPublish(ctx.arena, request) catch |err| return writePublishError(out, err);
    defer plan.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try @import("../ops/publish_json.zig").writePlan(&json, &plan);
    try writeTextResult(out, document.written());
}

/// The `publish` tool.
pub fn publish(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request = try publishRequest(args);
    var report = ctx.ops.publish(ctx.arena, request) catch |err| return writePublishError(out, err);
    defer report.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try @import("../ops/publish_json.zig").writeReport(&json, &report);
    try writeTextResult(out, document.written());
}
