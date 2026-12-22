//! **Tripo, one approved step at a time** (docs/ASSETS.md → "Tripo"): the
//! requests and answers of `tripo_check`, `tripo_generate`, `tripo_poll`,
//! `tripo_download`, `tripo_import` and `tripo_jobs`. The person's key is never
//! in any of them.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// What `tripo_check` looks at and `tripo_generate` sends: a preset, its
/// pictures (project-relative), the job's name and any option changed.
pub const TripoPicturesRequest = struct {
    /// prop, character or character_part.
    preset: []const u8,
    /// A prop's one picture.
    image: []const u8 = "",
    /// A views preset's views, or `sheet` instead.
    front: []const u8 = "",
    left: []const u8 = "",
    back: []const u8 = "",
    right: []const u8 = "",
    /// Four views side by side on one transparent picture.
    sheet: []const u8 = "",
    /// The job's folder under art/tripo/; "" names it after the picture.
    job: []const u8 = "",
    /// Over the preset's options; null keeps the preset's.
    model: ?[]const u8 = null,
    quad: ?bool = null,
    face_limit: ?u32 = null,
    texture: ?bool = null,
    pbr: ?bool = null,
    texture_quality: ?[]const u8 = null,
};

/// `tripo_generate`: the pictures, and the summary `tripo_check` answered for
/// them — what the person's approval card shows. A summary that is not the
/// plan's own is refused, so the card can only say what is really sent.
pub const TripoGenerateRequest = struct {
    pictures: TripoPicturesRequest,
    summary: []const u8,
};

/// One finding of the free checks.
pub const TripoFinding = struct {
    /// "problem" stops the send; "warning" is said.
    severity: []const u8,
    /// The picture it is about ("front", "image", "sheet", "budget", "key"),
    /// or "" for all of them.
    about: []const u8,
    sentence: []const u8,
};

/// One picture a plan sends.
pub const TripoSend = struct {
    /// "image", or the view.
    view: []const u8,
    /// Project-relative (a sheet's cut lands under the job's folder).
    path: []const u8,
    bytes: u64,
};

/// What `tripo_check` found and what generating would do; `tripo_generate`
/// answers the same, with the task it created.
pub const TripoPlanResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was checked or sent ("" when it ran).
    refused: []const u8 = "",
    /// The job's folder name under art/tripo/.
    job: []const u8 = "",
    preset: []const u8 = "",
    /// Tripo's endpoint under its base URL.
    endpoint: []const u8 = "",
    /// The options in a few words (model, quad, faces, texture, PBR).
    options: []const u8 = "",
    sends: []const TripoSend = &.{},
    expected_credits: u32 = 0,
    /// Where that figure comes from (an estimate, or the last job's cost).
    expected_source: []const u8 = "",
    budget: u32 = 0,
    /// What the budget has left before this job.
    budget_left: f64 = 0,
    key_set: bool = false,
    findings: []const TripoFinding = &.{},
    /// The approval card's line: pass it to `tripo_generate` unchanged.
    summary: []const u8 = "",
    /// `tripo_generate`: the task Tripo created and the job file written.
    task_id: []const u8 = "",
    job_file: []const u8 = "",
    /// `tripo_generate`: the account's credits before the task.
    balance: ?f64 = null,
    /// `tripo_generate` in the editor: what happens now that the job runs
    /// in the background ("" when it was sent in line).
    next: []const u8 = "",

    pub fn deinit(self: *TripoPlanResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `tripo_poll` and `tripo_download`: one job by its folder name.
pub const TripoJobRequest = struct {
    job: []const u8,
};

/// `tripo_import`: a downloaded job into `assets/`.
pub const TripoImportRequest = struct {
    job: []const u8,
    /// The folder under assets/; "" is `models/tripo`.
    into: []const u8 = "",
    /// Stand it this many metres tall.
    fit_height: ?f32 = null,
};

/// `tripo_clean`: a downloaded job's model made into a GLB in Blender.
pub const TripoCleanRequest = struct {
    job: []const u8,
    /// Scale it to this many metres tall; null keeps the file's own size.
    height: ?f32 = null,
    /// Turn it about the up axis, in degrees (Tripo's models face glTF's
    /// front, so 0 unless the person sees otherwise).
    turn_degrees: f32 = 0,
};

/// What the clean-up measured, from Blender's answer and the engine's own
/// reading of the GLB it wrote.
pub const TripoCleanStats = struct {
    /// "fbx" or "glb": what the download was.
    source_format: []const u8 = "",
    meshes: u32 = 0,
    /// Before and after the weld by position.
    vertices_before: u32 = 0,
    vertices: u32 = 0,
    welded: u32 = 0,
    faces: u32 = 0,
    /// Four-sided faces, kept in the `.blend` (a GLB is triangles).
    quads: u32 = 0,
    /// Width, depth and height in metres (Blender's X, Y, Z).
    size: [3]f32 = .{ 0, 0, 0 },
    /// The largest scale the file's own transforms carried, now baked into
    /// the mesh: 0.01 for a file in centimetres.
    unit_scale: f32 = 1,
    /// What the engine's glTF loader read in the GLB.
    primitives: u32 = 0,
};

/// `tripo_clean`'s pictures: the cleaned model as zigame's own renderer draws
/// it (`render_asset`'s studio), before it is imported (D44 → 3).
pub const TripoViews = struct {
    /// The labelled sheet of every view; "" when nothing was drawn.
    sheet: []const u8 = "",
    /// The views drawn, in order, and each one's picture.
    views: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    /// Why nothing was drawn (no GPU here), in a sentence; "" when drawn.
    refused: []const u8 = "",
};

/// What `tripo_poll`, `tripo_download` and `tripo_import` say about a job.
pub const TripoJobResult = struct {
    arena: *std.heap.ArenaAllocator,
    refused: []const u8 = "",
    job: []const u8 = "",
    /// Tripo's word for the task, or `downloaded` / `imported`.
    status: []const u8 = "",
    progress: u8 = 0,
    /// The task ended (with a model or without).
    finished: bool = false,
    /// The sentence that ended it without a model.
    failure: []const u8 = "",
    /// Unfinished past `job.timeout_seconds`.
    timed_out: bool = false,
    /// Unfinished: when to ask again.
    next_poll_seconds: u32 = 0,
    credits_used: ?f64 = null,
    /// `tripo_download`: the files written; `tripo_import`: the asset.
    files: []const []const u8 = &.{},
    /// What to do next, in a sentence.
    next: []const u8 = "",
    warnings: []const []const u8 = &.{},
    /// `tripo_clean`: what it measured.
    clean: ?TripoCleanStats = null,
    /// `tripo_clean`: its pictures of the cleaned model, or why there are none.
    views: ?TripoViews = null,
    /// `tripo_clean`: the sheet's PNG, for a door that shows it (the MCP
    /// tool's image block); never written as text.
    views_png: []const u8 = "",
    /// In the editor: a step of this job runs in the background (the Tripo
    /// card in the chat shows it).
    running: bool = false,

    pub fn deinit(self: *TripoJobResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// One job `tripo_jobs` lists.
pub const TripoJobRow = struct {
    job: []const u8,
    preset: []const u8,
    status: []const u8,
    task_id: []const u8,
    expected_credits: u32,
    credits_used: ?f64,
    submitted_at: []const u8,
    model: []const u8,
    /// The GLB `tripo_clean` made, once cleaned.
    cleaned: []const u8 = "",
    imported: []const u8,
};

/// `tripo_jobs`: every job, the budget and whether the person linked Tripo.
pub const TripoJobsResult = struct {
    arena: *std.heap.ArenaAllocator,
    key_set: bool = false,
    budget: u32 = 0,
    /// What the jobs spent and hold.
    charged: f64 = 0,
    /// The file that says what was spent, or may be, and cannot be read, and
    /// why ("" when all of them can). `budget` is 0 then: nothing is sent.
    unread: []const u8 = "",
    jobs: []const TripoJobRow = &.{},
    presets: []const TripoPresetRow = &.{},

    pub fn deinit(self: *TripoJobsResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// A preset as `tripo_jobs` lists it.
pub const TripoPresetRow = struct {
    name: []const u8,
    purpose: []const u8,
    /// "image" or "views".
    input: []const u8,
    options: []const u8,
    expected_credits: u32,
};
