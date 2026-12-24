//! MCP handlers for Tripo on the person's own account (docs/ASSETS.md →
//! "Tripo"): `tripo_check`, `tripo_generate`, `tripo_poll`, `tripo_download`,
//! `tripo_clean`, `tripo_import`, `tripo_jobs`. Each is one `api.Ops` call; a refusal is an
//! error result in words. No handler reads, writes or answers the key.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const asset_path = @import("../assets/asset_path.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;

pub fn tripoCheck(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.tripoCheck(ctx.arena, try pictures(args)) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    if (result.refused.len > 0) return writeRefusal(ctx, out, "Nothing was checked", result.refused);
    try writePlan(ctx, out, &result, referencePicture(ctx, try pictures(args)));
}

/// What a picture block may carry: under the 5 MB a model takes once in
/// base64, and no side over the 8000 px it reads.
const max_picture_bytes = 3 << 20;
const max_picture_side = 8000;

/// The picture `tripo_check` shows the person with its plan (D44 → 3: each
/// result is shown before the next step): the sheet, else the one image, else
/// the first view given. Read only once the op has accepted the paths, only
/// inside the project, only a PNG small enough for a picture block; "" else.
fn referencePicture(ctx: Context, request: api.TripoPicturesRequest) []const u8 {
    const given = [_][]const u8{ request.sheet, request.image, request.front, request.left, request.back, request.right };
    const path = for (given) |candidate| {
        if (candidate.len > 0) break candidate;
    } else return "";
    const clean = ctx.arena.dupe(u8, path) catch return "";
    std.mem.replaceScalar(u8, clean, '\\', '/');
    if (std.fs.path.isAbsolute(clean) or asset_path.escapesProject(clean)) return "";
    const bytes = tools.readProjectFile(ctx, clean) catch return "";
    if (bytes.len > max_picture_bytes or bytes.len < 24) return "";
    if (!std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, bytes[12..16], "IHDR")) return "";
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0 or width > max_picture_side or height > max_picture_side) return "";
    return bytes;
}

pub fn tripoGenerate(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.tripoGenerate(ctx.arena, .{
        .pictures = try pictures(args),
        .summary = try args.requiredString("summary"),
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    if (result.refused.len > 0) return writeRefusal(ctx, out, "Nothing was sent to Tripo", result.refused);
    try writePlan(ctx, out, &result, "");
}

pub fn tripoPoll(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.tripoPoll(ctx.arena, .{ .job = try args.requiredString("job") }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeJob(ctx, out, &result, "Not polled");
}

pub fn tripoDownload(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var result = ctx.ops.tripoDownload(ctx.arena, .{ .job = try args.requiredString("job") }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeJob(ctx, out, &result, "Nothing was downloaded");
}

pub fn tripoImport(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var fit_height: ?f32 = null;
    if (args.get("fit_height") != null) {
        const height = try args.optionalF32("fit_height", 0);
        if (!(height > 0) or !std.math.isFinite(height)) return args.fail("argument \"fit_height\" is a height in metres, more than 0", .{});
        fit_height = height;
    }
    var result = ctx.ops.tripoImport(ctx.arena, .{
        .job = try args.requiredString("job"),
        .into = try args.optionalString("into") orelse "",
        .fit_height = fit_height,
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeJob(ctx, out, &result, "Nothing was imported");
}

pub fn tripoClean(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var height: ?f32 = null;
    if (args.get("height") != null) {
        const metres = try args.optionalF32("height", 0);
        if (!(metres > 0) or !std.math.isFinite(metres)) return args.fail("argument \"height\" is a height in metres, more than 0", .{});
        height = metres;
    }
    var result = ctx.ops.tripoClean(ctx.arena, .{
        .job = try args.requiredString("job"),
        .height = height,
        .turn_degrees = try args.optionalF32("turn_degrees", 0),
    }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    try writeJob(ctx, out, &result, "Nothing was cleaned");
}

pub fn tripoJobs(ctx: Context, args: Args, out: *Stringify) CallError!void {
    _ = args;
    var result = ctx.ops.tripoJobs(ctx.arena) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.write(.{
        .key_set = result.key_set,
        .budget = result.budget,
        .charged = result.charged,
        .unread = result.unread,
        .jobs = result.jobs,
        .presets = result.presets,
    });
    try writeTextResult(out, document.written());
}

/// The pictures and options both `tripo_check` and `tripo_generate` take.
fn pictures(args: Args) CallError!api.TripoPicturesRequest {
    var request: api.TripoPicturesRequest = .{
        .preset = try args.requiredString("preset"),
        .image = try args.optionalString("image") orelse "",
        .front = try args.optionalString("front") orelse "",
        .left = try args.optionalString("left") orelse "",
        .back = try args.optionalString("back") orelse "",
        .right = try args.optionalString("right") orelse "",
        .sheet = try args.optionalString("sheet") orelse "",
        .job = try args.optionalString("job") orelse "",
        .model = try args.optionalString("model"),
        .quad = try args.optionalBool("quad"),
        .texture = try args.optionalBool("texture"),
        .pbr = try args.optionalBool("pbr"),
        .texture_quality = try args.optionalString("texture_quality"),
    };
    if (args.get("face_limit") != null) request.face_limit = try args.optionalU32("face_limit", 0);
    return request;
}

fn writePlan(ctx: Context, out: *Stringify, result: *const api.TripoPlanResult, picture: []const u8) CallError!void {
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer, .options = .{ .emit_null_optional_fields = false } };
    try json.write(.{
        .job = result.job,
        .preset = result.preset,
        .options = result.options,
        .sends = result.sends,
        .expected_credits = result.expected_credits,
        .expected_source = result.expected_source,
        .budget = result.budget,
        .budget_left = result.budget_left,
        .key_set = result.key_set,
        .findings = result.findings,
        .summary = result.summary,
        .task_id = if (result.task_id.len > 0) result.task_id else null,
        .job_file = if (result.job_file.len > 0) result.job_file else null,
        .balance = result.balance,
        .next = if (result.next.len > 0) result.next else null,
    });
    try writeTextAndPicture(ctx, out, document.written(), picture);
}

fn writeJob(ctx: Context, out: *Stringify, result: *const api.TripoJobResult, refusal_prefix: []const u8) CallError!void {
    if (result.refused.len > 0) return writeRefusal(ctx, out, refusal_prefix, result.refused);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer, .options = .{ .emit_null_optional_fields = false } };
    try json.write(.{
        .job = result.job,
        .status = result.status,
        .progress = result.progress,
        .finished = result.finished,
        .failure = if (result.failure.len > 0) result.failure else null,
        .timed_out = if (result.timed_out) true else null,
        .next_poll_seconds = if (result.next_poll_seconds > 0) result.next_poll_seconds else null,
        .credits_used = result.credits_used,
        .files = result.files,
        .warnings = if (result.warnings.len > 0) result.warnings else null,
        .next = result.next,
        .running = if (result.running) true else null,
        .clean = result.clean,
        // `tripo_clean`'s pictures; `path` is the sheet, so the chat's tool
        // card links it.
        .views = result.views,
        .path = if (result.views) |views| (if (views.sheet.len > 0) views.sheet else null) else null,
    });
    try writeTextAndPicture(ctx, out, document.written(), result.views_png);
}

/// A text result, plus a PNG as an image block when there is one: the agent
/// sees it, and the chat shows it as a picture card.
fn writeTextAndPicture(ctx: Context, out: *Stringify, text: []const u8, png: []const u8) CallError!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, text);
    if (png.len > 0) {
        const encoder = std.base64.standard.Encoder;
        const encoded = encoder.encode(try ctx.arena.alloc(u8, encoder.calcSize(png.len)), png);
        try out.beginObject();
        try out.objectField("type");
        try out.write("image");
        try out.objectField("data");
        try out.write(encoded);
        try out.objectField("mimeType");
        try out.write("image/png");
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

fn writeRefusal(ctx: Context, out: *Stringify, prefix: []const u8, refused: []const u8) CallError!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, try std.fmt.allocPrint(ctx.arena, "{s}: {s}", .{ prefix, refused }));
    try out.endArray();
    try out.objectField("isError");
    try out.write(true);
    try out.endObject();
}

test {
    _ = @import("tripo_tools_tests.zig");
}
