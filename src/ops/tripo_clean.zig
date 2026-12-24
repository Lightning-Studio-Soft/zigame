//! **The free clean-up in Blender** (`tripo_clean`; D44 → 3, free steps run
//! unasked; docs/ASSETS.md → "Tripo"): a downloaded job's model, a GLB or a quad
//! model's FBX, made into a GLB that stands on its feet with its seams welded.
//! `tripo_import` takes a download that was never cleaned as well.
//!
//! One headless Blender job (`blender/bridge.zig`, `--disable-autoexec`, the
//! engine's own script `tripo/clean.py`) on this machine, nothing sent
//! anywhere: the download imported into an empty scene, every transform baked
//! (the file's units become metres), turned and sized when the caller asks,
//! the pivot put at the feet, the vertices welded by position, then exported
//! to `art/tripo/<job>/clean/<job>.glb` and saved as `art/tripo/<job>/<job>.blend`
//! — the quads kept there for `art_check_mesh`. The engine reads the GLB back
//! before the job is recorded as cleaned, then draws it through `render_asset`'s
//! studio (`.zigame/captures/views/tripo-<job>/`), so the person sees it the
//! engine's way before `tripo_import` takes it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const tripo_ops = @import("tripo_ops.zig");
const blender_ops = @import("blender_ops.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const blender = @import("../blender/blender.zig");
const gltf = @import("../assets/gltf.zig");
const tripo = @import("../tripo/mod.zig");
const log = @import("../util/log.zig").scoped(.assets);

const job_mod = tripo.job;
const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Dir = std.Io.Dir;

/// Vertices closer than this are one (0.01 mm: CharLab's weld, which mends a
/// GLB's seam splits and joins nothing a model means to keep apart).
pub const weld_metres: f32 = 0.00001;

/// The parameters `clean.py` reads.
const Params = struct {
    source: []const u8,
    weld: f32 = weld_metres,
    height: f32 = 0,
    turn: f32 = 0,
    name: []const u8,
};

/// What `clean.py` answers (a fake Blender's answer has none of it).
const Answer = struct {
    ok: bool = true,
    refused: []const u8 = "",
    source_format: []const u8 = "",
    meshes: u32 = 0,
    vertices_before: u32 = 0,
    vertices: u32 = 0,
    welded: u32 = 0,
    faces: u32 = 0,
    quads: u32 = 0,
    size: [3]f32 = .{ 0, 0, 0 },
    unit_scale: f32 = 1,
};

/// `tripo_clean` (the vtable entry).
pub fn opTripoClean(ctx: *anyopaque, allocator: Allocator, request: api.TripoCleanRequest) api.Error!api.TripoJobResult {
    const session = tripo_ops.sessionOf(ctx);
    var result = api.TripoJobResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    if (!session.trusted) {
        result.refused = blender_ops.untrusted_sentence;
        return result;
    }
    var record = try tripo_ops.loadJob(session, arena, request.job, &result) orelse return result;
    if (record.model.len == 0) {
        result.refused = if (record.ended())
            try std.fmt.allocPrint(arena, "job {s} ended without a model: nothing to clean", .{record.name})
        else
            try std.fmt.allocPrint(arena, "job {s} has no model here yet: tripo_download it first", .{record.name});
        return result;
    }
    const extension = std.fs.path.extension(record.model);
    const known = for ([_][]const u8{ ".fbx", ".glb", ".gltf" }) |wanted| {
        if (std.ascii.eqlIgnoreCase(extension, wanted)) break true;
    } else false;
    if (!known) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is neither FBX nor GLB: nothing to clean", .{record.model});
        return result;
    }
    const outside = try std.fmt.allocPrint(arena, "{s}/{s}/job.json names a model outside the project: nothing was cleaned", .{ job_mod.root_dir, record.name });
    const source = session.project.resolve(arena, record.model) catch {
        result.refused = outside;
        return result;
    };
    if (!session.project.exists(record.model)) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is not there: tripo_download job={s} brings it again", .{ record.model, record.name });
        return result;
    }
    if (request.height) |height| {
        if (!(height > 0 and height < 1000)) {
            result.refused = "height: a size in metres above 0 (1.8 for a person), or leave it out to keep the file's own";
            return result;
        }
    }
    if (!std.math.isFinite(request.turn_degrees)) {
        result.refused = "turn_degrees: a number of degrees about the up axis";
        return result;
    }

    const cleaned_path = try std.fmt.allocPrint(arena, "{s}/{s}/clean/{s}.glb", .{ job_mod.root_dir, record.name, record.name });
    const blend_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}.blend", .{ job_mod.root_dir, record.name, record.name });
    const out_absolute = session.project.resolveForWrite(arena, cleaned_path) catch {
        result.refused = outside;
        return result;
    };
    const blend_absolute = session.project.resolveForWrite(arena, blend_path) catch {
        result.refused = outside;
        return result;
    };

    var environment = try blender_ops.Environment.init(session);
    defer environment.deinit();
    const located = switch (try blender_ops.requireBlender(session, arena, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return result;
        },
    };
    if (std.fs.path.dirname(out_absolute)) |parent| Dir.cwd().createDirPath(session.io, parent) catch return error.IoFailed;
    const params = std.json.Stringify.valueAlloc(arena, Params{
        .source = source,
        .height = request.height orelse 0,
        .turn = request.turn_degrees,
        .name = record.name,
    }, .{}) catch return error.OutOfMemory;
    // The bridge's `export` kind: the job ends in a GLB at `out` (the fake
    // Blender of the tests copies its cube there).
    const outcome = blender_ops.runJob(session, arena, environment.env, located, .{
        .kind = "export",
        .script = tripo.clean_script,
        .params_json = params,
        .file = blend_absolute,
        .file_exists = false,
        .save = true,
        .out = out_absolute,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
    }, true) catch |err| {
        log.err("tripo_clean: {s}", .{@errorName(err)});
        return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
    };
    if (!outcome.ok()) {
        result.refused = if (outcome.ended.len > 0)
            try std.fmt.allocPrint(arena, "{s} was not cleaned, and nothing was recorded: {s}", .{ record.model, outcome.ended })
        else if (outcome.refused.len > 0)
            try std.fmt.allocPrint(arena, "the clean-up refused {s}: {s}", .{ record.model, outcome.refused })
        else if (outcome.exit_code == 0)
            "Blender ran but the clean-up answered nothing; nothing was recorded"
        else
            try std.fmt.allocPrint(arena, "Blender exited with exit {d} cleaning {s}, and nothing was recorded; the end of its output: {s}", .{ outcome.exit_code, record.model, std.mem.trim(u8, blender.report.tail(outcome.stderr, 600), " \t\r\n") });
        return result;
    }
    const answer = std.json.parseFromSliceLeaky(Answer, arena, outcome.result_json.?, .{ .ignore_unknown_fields = true }) catch Answer{};
    if (!answer.ok) {
        result.refused = try std.fmt.allocPrint(arena, "the clean-up refused {s}: {s}", .{ record.model, answer.refused });
        return result;
    }

    // What the engine reads in it: the same loader every scene uses.
    const bytes = session.project.readFile(arena, cleaned_path, 512 << 20) catch {
        result.refused = try std.fmt.allocPrint(arena, "Blender said it cleaned {s}, but {s} is not there", .{ record.model, cleaned_path });
        return result;
    };
    var diag = gltf.Diag{};
    var model = gltf.parse(arena, bytes, null, &diag) catch |err| {
        result.refused = try std.fmt.allocPrint(arena, "the engine cannot read {s}: {s} {s}", .{ cleaned_path, @errorName(err), diag.message() });
        return result;
    };
    const primitives: u32 = @intCast(model.primitives.len);
    model.deinit();
    if (primitives == 0) {
        result.refused = try std.fmt.allocPrint(arena, "{s} holds no mesh the engine can draw", .{cleaned_path});
        return result;
    }

    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, cleaned_path);
    record.cleaned = cleaned_path;
    record.blend = "";
    if (session.project.exists(blend_path)) {
        record.blend = blend_path;
        try files.append(arena, blend_path);
    }
    record.status = "cleaned";
    const job_file = try job_mod.pathOf(arena, record.name);
    if (try tripo_ops.writeOrSay(session, arena, job_file, try job_mod.render(arena, record))) |why| {
        result.refused = why;
        return result;
    }
    try files.append(arena, job_file);
    tripo_ops.checkpoint(session, try std.fmt.allocPrint(arena, "tripo: clean {s} into {s}", .{ record.name, cleaned_path }));

    result.status = "cleaned";
    result.finished = true;
    result.progress = 100;
    result.credits_used = record.credits_used;
    result.files = files.items;
    result.clean = .{
        .source_format = answer.source_format,
        .meshes = answer.meshes,
        .vertices_before = answer.vertices_before,
        .vertices = answer.vertices,
        .welded = answer.welded,
        .faces = answer.faces,
        .quads = answer.quads,
        .size = answer.size,
        .unit_scale = answer.unit_scale,
        .primitives = primitives,
    };
    // Shown before the next step (D44 → 3): the cleaned model as the engine
    // draws it. Not in `files` — the pictures are a look, not project content.
    const views = try drawViews(session, allocator, arena, record.name, cleaned_path, &result.views_png);
    result.views = views;
    const look = if (views.sheet.len > 0)
        try std.fmt.allocPrint(arena, "look at {s} (the engine's own views of it) with the person first; then ", .{views.sheet})
    else
        try std.fmt.allocPrint(arena, "look at it first (render_asset file={s} draws it where a GPU is); then ", .{cleaned_path});
    result.next = if (record.blend.len > 0)
        try std.fmt.allocPrint(arena, "{s}tripo_import job={s} brings {s} into assets/{s}/; art_check_mesh file={s} checks the mesh (free)", .{ look, record.name, cleaned_path, tripo_ops.default_into, record.blend })
    else
        try std.fmt.allocPrint(arena, "{s}tripo_import job={s} brings {s} into assets/{s}/ (no .blend was saved, so art_check_mesh has nothing to read)", .{ look, record.name, cleaned_path, tripo_ops.default_into });
    log.info("tripo_clean {s}: {s} -> {s}, {d} vertices welded, {d} quads, {d} primitives", .{ record.name, record.model, cleaned_path, answer.welded, answer.quads, primitives });
    return result;
}

/// The views `tripo_clean` draws: the four sides a person checks a model
/// from, at a size a chat card shows whole.
pub const view_names = [_][]const u8{ "three_quarter", "front", "left", "back" };
pub const view_side: u32 = 384;
/// A sheet larger than this is named but not carried as an image (an MCP
/// image block stays under the 5 MB a model takes once in base64).
pub const max_picture_bytes = 3 << 20;

/// The cleaned model drawn through `render_asset`'s studio into
/// `.zigame/captures/views/tripo-<job>/` (its own folder, apart from the
/// imported asset's), copied into `arena`; the sheet's bytes go to `sheet_png`.
/// Without a GPU, or when the draw fails, the clean still stands and
/// `refused` says why there are no pictures.
fn drawViews(session: *Session, allocator: Allocator, arena: Allocator, job: []const u8, cleaned_path: []const u8, sheet_png: *[]const u8) api.Error!api.TripoViews {
    const out_dir = try std.fmt.allocPrint(arena, ".zigame/captures/views/tripo-{s}", .{job});
    var drawn = asset_render_ops.renderAsset(session, allocator, .{
        .file = cleaned_path,
        .views = &view_names,
        .width = view_side,
        .height = view_side,
        .out_dir = out_dir,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(arena, "the views of {s} could not be drawn ({s}); the clean-up itself stands", .{ cleaned_path, @errorName(err) }) },
    };
    defer drawn.deinit();
    if (!drawn.ok) return .{ .refused = try arena.dupe(u8, drawn.refused) };
    const names = try arena.alloc([]const u8, drawn.views.len);
    for (names, drawn.views) |*name, view| name.* = try arena.dupe(u8, view);
    const paths = try arena.alloc([]const u8, drawn.paths.len);
    for (paths, drawn.paths) |*path, drawn_path| path.* = try arena.dupe(u8, drawn_path);
    const sheet = try arena.dupe(u8, drawn.sheet);
    sheet_png.* = session.project.readFile(arena, sheet, max_picture_bytes) catch |err| blk: {
        log.warn("tripo_clean {s}: {s} is named but not carried ({s})", .{ job, sheet, @errorName(err) });
        break :blk "";
    };
    return .{ .sheet = sheet, .views = names, .paths = paths };
}

test {
    _ = @import("tripo_clean_tests.zig");
}
