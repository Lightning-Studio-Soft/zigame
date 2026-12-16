//! The ops contract's types for the art pipeline: where Blender is, setting it up, running a
//! script or a stage, rendering, exporting, the stage checks.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Diagnostic = api.Diagnostic;
const freeArena = api.freeArena;

// ─── Blender (Phase 23, docs/ASSETS.md → "The art pipeline") ──
//
// Every answer below owns an arena: free it with its `deinit`. A refusal — no
// Blender, an untrusted project, a file outside `art/` — is an ANSWER with
// `ok = false` and the reason in `refused`, never an error, so the tool's text
// says what to do and the chat can show the setup card on it.

/// Where Blender was found (`blender_status`).
pub const BlenderSource = enum {
    /// Nowhere.
    none,
    /// `ZIGAME_BLENDER` names it.
    explicit,
    /// On `PATH`.
    path,
    /// zigame's per-user tools folder (what `setup_blender` installs into).
    zigame_tools,
    /// `Program Files\Blender Foundation\Blender <version>` (Windows).
    program_files,
    /// Steam's `steamapps\common\Blender` (Windows).
    steam,
    /// `/Applications/Blender.app` (macOS).
    applications,
    /// `/snap/bin/blender` (Linux).
    snap,
    /// The Flatpak export (Linux).
    flatpak,
};

/// One `.blend` under `art/` and where it exports to (`blender_status`).
pub const ArtFile = struct {
    /// Project-relative, forward slashes: `art/hero.blend`.
    path: []const u8,
    /// Its `assets/` twin: the sidecar's `to`, else `assets/models/<name>.glb`.
    exports_to: []const u8,
    /// The twin is on disk.
    exported: bool,
    /// An `art/<name>.blend.export.json` names the twin.
    sidecar: bool,
    /// Its sidecar says `"export": false`: rendered only, exported nowhere
    /// (`exports_to` is "").
    render_only: bool = false,
};

/// `blender_status`'s answer: what this machine has and what the tools need.
pub const BlenderStatus = struct {
    arena: *std.heap.ArenaAllocator,
    found: bool = false,
    /// The executable's absolute path ("" when none).
    executable: []const u8 = "",
    /// `major.minor.patch` as `blender --version` printed it ("" when unknown).
    version: []const u8 = "",
    source: BlenderSource = .none,
    /// zigame's add-on is in this Blender's user scripts, byte for byte the
    /// engine's, with the startup script that enables it.
    addon_installed: bool = false,
    /// That user scripts folder ("" when no Blender or no version).
    addon_dir: []const u8 = "",
    /// A Blender window with the add-on is listening (its session file names
    /// a port that answers), so `blender_run` can work in it.
    connected: bool = false,
    /// The release `setup_blender` installs (`blender/install.zig`).
    pinned_version: []const u8 = "",
    /// This platform has a pin, so `setup_blender` can install.
    installable: bool = false,
    /// Where `setup_blender` puts it (the per-user tools folder).
    install_dir: []const u8 = "",
    /// Every `.blend` under `art/`.
    art: []const ArtFile = &.{},
    /// Why the Blender tools cannot run right now ("" when they can): the
    /// sentence they answer, naming the person's door (`/blender`).
    problem: []const u8 = "",

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderStatus) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `setup_blender`'s request.
pub const BlenderSetupRequest = struct {
    /// Download and install even when a Blender is already found.
    force: bool = false,
};

/// `setup_blender`'s answer (the person's action: the setup card, `zigame
/// blender <dir> setup`; never a tool).
pub const BlenderSetupResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// A Blender with the add-on is ready (found, or just installed).
    installed: bool = false,
    /// One was already there: nothing was downloaded.
    already: bool = false,
    executable: []const u8 = "",
    version: []const u8 = "",
    /// How the download was checked ("its SHA-256 is the one this engine pins …").
    proof: []const u8 = "",
    /// Why nothing was installed ("" when it was), in a person's words.
    refused: []const u8 = "",
    addon_installed: bool = false,
    addon_dir: []const u8 = "",
    milliseconds: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderSetupResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `blender_run`'s request: a Python script, or one of the engine's shipped
/// pipeline stages, against a `.blend` under `art/`.
pub const BlenderRunRequest = struct {
    /// Python, run with `zigame.params` (the parameters) and `zigame.result(x)`
    /// (what to answer) in scope. "" when `stage` names a shipped script.
    script: []const u8 = "",
    /// A shipped stage (`blender/scripts.zig`: `base_mesh`, `retopo`, `uvs`,
    /// `materials`, `rig`, `poses`, `character`, `lods`, …). "" for `script`.
    stage: []const u8 = "",
    /// A JSON object the script reads as `zigame.params`.
    params_json: []const u8 = "{}",
    /// Project-relative `.blend` under `art/`; made when it does not exist.
    file: []const u8 = "",
    /// Save the file after the script.
    save: bool = true,
    /// Run headless even when a Blender window is connected.
    background: bool = false,
};

/// How a Blender job ran.
pub const BlenderMode = enum {
    /// `blender --background …`, a process per job.
    background,
    /// In the connected Blender window, through zigame's add-on.
    window,
};

/// `blender_run`'s answer.
pub const BlenderRunResult = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    /// Why it did not run ("" when it ran).
    refused: []const u8 = "",
    exit_code: i32 = 0,
    /// What the script answered through `zigame.result(...)`, as JSON ("" for nothing).
    result_json: []const u8 = "",
    /// Blender's output (the tail, capped).
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    milliseconds: u64 = 0,
    mode: BlenderMode = .background,
    /// The file it ran against (project-relative).
    file: []const u8 = "",
    /// The stage it ran ("" for a script).
    stage: []const u8 = "",
    /// Where the script was kept, project-relative (`art/scripts/<blend>-<n>.py`;
    /// "" for a stage, or a refused run): the person can read and run it again.
    script_path: []const u8 = "",

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderRunResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `blender_render`'s request: named views of a `.blend`, to PNGs.
pub const BlenderRenderRequest = struct {
    /// Project-relative `.blend` under `art/`.
    file: []const u8,
    /// `front`, `back`, `left`, `right`, `top`, `three_quarter`, or
    /// `turntable` (`turntable_frames` pictures round the model). Empty:
    /// `front` and `three_quarter`. Each is named for the side of the model
    /// it shows: `left` is the model's own left.
    views: []const []const u8 = &.{},
    turntable_frames: u32 = 8,
    width: u32 = 512,
    height: u32 = 512,
    /// The object to frame ("" frames everything visible).
    object: []const u8 = "",
    /// Where the PNGs go, project-relative under `.zigame/blender/` ("" is
    /// `.zigame/blender/renders/<name>/`).
    out_dir: []const u8 = "",
};

/// `blender_render`'s answer.
pub const BlenderRenderResult = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    exit_code: i32 = 0,
    /// The PNGs, project-relative, in the order asked (a turntable's frames
    /// as `turntable_00.png` …).
    paths: []const []const u8 = &.{},
    out_dir: []const u8 = "",
    stderr: []const u8 = "",
    milliseconds: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderRenderResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `blender_export`'s request: a `.blend` to glTF under `assets/`.
pub const BlenderExportRequest = struct {
    /// Project-relative `.blend` under `art/`.
    file: []const u8,
    /// Where the `.glb` goes, under `assets/` ("" is the file's sidecar `to`,
    /// else `assets/models/<name>.glb`).
    to: []const u8 = "",
    /// Export only this object and what it needs ("" exports everything visible).
    object: []const u8 = "",
};

/// `blender_export`'s answer: the file, and what the engine read in it.
pub const BlenderExportResult = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    exit_code: i32 = 0,
    /// Project-relative, forward slashes.
    asset_path: []const u8 = "",
    bytes: u64 = 0,
    primitives: u32 = 0,
    skins: u32 = 0,
    animations: u32 = 0,
    /// Most morph targets on one primitive.
    morph_targets: u32 = 0,
    /// The engine's loader's warnings, and the exporter's.
    warnings: []const []const u8 = &.{},
    stderr: []const u8 = "",
    milliseconds: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderExportResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// Which stage check (`art_check_mesh`, `art_check_rig`, `art_check_animation`).
pub const ArtCheckKind = enum { mesh, rig, animation };

/// A stage check's request.
pub const ArtCheckRequest = struct {
    /// Project-relative `.blend` under `art/`.
    file: []const u8,
    /// The object (mesh) or armature to check ("" picks the first).
    object: []const u8 = "",
    /// The mesh check's triangle budget.
    triangle_budget: u32 = 20000,
    /// The rig check renders its worst bent poses to PNGs (a contact sheet).
    render_poses: bool = true,
    /// More of the check's parameters, a JSON object merged over the fields
    /// above (thresholds, the rig's bend angle: docs/ASSETS.md -> "The stage
    /// checks").
    params_json: []const u8 = "{}",
};

/// A stage check's answer: the numbers, and what they mean.
pub const ArtCheckResult = struct {
    arena: *std.heap.ArenaAllocator,
    kind: ArtCheckKind = .mesh,
    ok: bool = false,
    refused: []const u8 = "",
    exit_code: i32 = 0,
    /// The check script's JSON, verbatim (the numbers the agent quotes).
    report_json: []const u8 = "",
    /// Each finding with its severity, on the `.blend`'s path.
    findings: []const Diagnostic = &.{},
    /// PNGs the check rendered (the rig's worst poses), project-relative.
    renders: []const []const u8 = &.{},
    stderr: []const u8 = "",
    milliseconds: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *ArtCheckResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `blender_stages`' request: every stage, or one stage's parameters.
pub const BlenderStagesRequest = struct {
    /// A stage's name; "" lists them all (names and one line each).
    stage: []const u8 = "",
};

/// One parameter a stage takes, as its script's header says it
/// (`blender/stage_params.zig`).
pub const BlenderStageParam = struct {
    name: []const u8,
    /// `string`, `number`, `integer`, `boolean`, `number[3]`, `"a" | "b"`,
    /// `object{a, b}`, `object`, `array`.
    kind: []const u8,
    /// As the header writes it ("" for none, or worked out from others).
    default: []const u8 = "",
    about: []const u8,
};

/// A stage: its line, and (when one was asked for) its parameters.
pub const BlenderStageInfo = struct {
    name: []const u8,
    summary: []const u8,
    params: []const BlenderStageParam = &.{},
    /// The stages it runs in turn with one parameter set (`character`).
    runs: []const []const u8 = &.{},
};

/// `blender_stages`' answer. Needs no Blender.
pub const BlenderStagesResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// One entry each, or the one asked for with its parameters.
    stages: []const BlenderStageInfo = &.{},
    /// A stage nobody knows ("" otherwise): the names it could be.
    refused: []const u8 = "",

    /// Free the answer (its arena).
    pub fn deinit(self: *BlenderStagesResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};
