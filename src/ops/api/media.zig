//! The ops contract's types for what a game looks and sounds like: the camera a picture is taken
//! from, the debug draw, screenshots and captures, sounds, assets and their credits, made sounds
//! and music, the buses.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;
const freeArena = api.freeArena;

pub const CameraChoice = enum { game, editor };

/// **Which debug-draw layers are on**:
/// colliders, triggers, probes, frustum, lights, audio,
/// waypoints, contacts, chunks. A struct of bools; `Toggles.parse` / `format` are its
/// comma-list spelling.
pub const DebugDraw = @import("../../debug_draw/toggles.zig").Toggles;

/// One debug-draw layer, by name (the tools' enums are built from it).
pub const DebugDrawLayer = @import("../../debug_draw/toggles.zig").Layer;

/// A view of what a picture costs, in the picture's place: overdraw, lights,
/// detail levels … (docs/RENDERING.md → "Views of what a picture costs").
pub const DebugView = @import("../../debug_draw/views.zig").View;

/// Their names as a JSON array, for the tools' schemas.
pub const debug_view_names = blk: {
    var names: []const u8 = "[";
    for (@typeInfo(DebugView).@"enum".field_names, 0..) |name, index| names = names ++ (if (index == 0) "\"" else ",\"") ++ name ++ "\"";
    break :blk names ++ "]";
};

/// What a drawn view says, in numbers and in words.
pub const DebugViewSeen = @import("../../debug_draw/views.zig").Seen;

/// `set_debug_draw`: `only` replaces the whole set first (null keeps what is
/// on), then `show` switches layers on and `hide` switches them off.
pub const DebugDrawRequest = struct {
    only: ?DebugDraw = null,
    show: DebugDraw = .{},
    hide: DebugDraw = .{},
};

/// The largest side of a picture any door renders: the GPU's
/// `maxTextureDimension2D` on every device this engine asks for. Past it,
/// wgpu-native's uncaptured validation error aborts the process.
pub const max_render_side: u32 = 8192;

/// A picture made by following light's paths (docs/RENDERING.md → "Path tracing").
pub const PathTraced = struct {
    /// Paths followed for every pixel: more is less grain and longer.
    samples: u32 = default_samples,

    pub const default_samples: u32 = 256;
    pub const most_samples: u32 = 16384;
    /// The largest picture the `screenshot` tool makes, in pixels and in paths
    /// altogether: whoever asked waits for it, and an editor gives it a share of every
    /// frame. The command line makes any.
    pub const most_pixels_in_editor: u64 = 8 << 20;
    pub const most_paths_in_editor: u64 = 600_000_000;

    /// Paths a pixel the tool follows at most in a picture of this size; 0 when it has
    /// too many pixels.
    pub fn mostInEditor(width: u32, height: u32) u32 {
        const pixels = @as(u64, width) * height;
        if (pixels > most_pixels_in_editor) return 0;
        return @intCast(@min(most_paths_in_editor / @max(pixels, 1), most_samples));
    }
};

pub const ScreenshotRequest = struct {
    /// Output PNG path, inside the project (relative, or absolute under its
    /// root) and ending in `.png`. Parent directories are created.
    path: []const u8,
    /// The command line's `--out`: an absolute path anywhere, any name. Every
    /// other door (the MCP tool, the editor) stays inside the project — a
    /// screenshot is not a mutating tool, so it runs without a prompt and in a
    /// read-only turn.
    allow_outside_project: bool = false,
    width: u32 = 1280,
    height: u32 = 720,
    camera: CameraChoice = .game,
    /// Render from a saved camera view instead of `camera`: a bookmark's slot
    /// (`"3"`) or its name (`project.json` → `editor.cameras`,
    /// docs/PROJECT_FORMAT.md → "`editor`"). Null uses `camera`.
    bookmark: ?[]const u8 = null,
    /// Debug-draw layers over the picture (`zigame screenshot --debug
    /// colliders,triggers`). Null draws what the session has on — in the
    /// editor, what the person is looking at; in a fresh CLI session, nothing.
    debug_draw: ?DebugDraw = null,
    /// A view of what the picture costs in its place, without the game's
    /// screens over it (`zigame screenshot --view overdraw`). It is asked for
    /// by name: one the editor shows is not in a picture that did not ask.
    view: DebugView = .none,
    /// Where what the view says goes, when somebody wants to read it.
    seen: ?*DebugViewSeen = null,
    /// For a caller that would rather have the picture now than hold the editor's window while a graphics driver compiles the
    /// scene's bounced light: whether it lacks that (`late_light`). Null waits for all of it.
    lacks_light: ?*bool = null,
    /// Follow light's paths instead of drawing as the game does (`zigame
    /// screenshot --path-traced`): seconds, and as right as the scene is.
    path_traced: ?PathTraced = null,
};

/// What a tool says of a picture that `lacks_light`.
pub const late_light = "The graphics driver is still compiling the scene's bounced_light. This picture has only the light that the editor's window shows so far: take it again in a few seconds to see the rest.";

/// A capture (docs/RENDERING.md → "Capture"): one frame at any size, full
/// resolution and never scaled — or, with `replay`, a recording re-run in a
/// second session at fixed steps and rendered frame by frame, at the project's
/// own render scale, into `out/`
/// (`frame_00001.png` …), the same digests the replay holds, and a video
/// when ffmpeg is on PATH. The MCP tool takes stills only; the sequence is
/// the person's command line (`zigame capture --replay`).
pub const CaptureRequest = struct {
    /// A `.png` for a still, a folder for a sequence; inside the project
    /// (relative, or absolute under its root) unless the command line says.
    /// With `replay`, a path ending in `.avi` or `.mp4` is the video alone,
    /// with sound: the `.avi` is the engine's own, the `.mp4` needs ffmpeg on
    /// PATH and is left as an `.avi` without it (docs/RENDERING.md → "Capture").
    out: []const u8,
    /// The command line's `--out`: an absolute path anywhere.
    allow_outside_project: bool = false,
    width: u32 = 3840,
    height: u32 = 2160,
    camera: CameraChoice = .game,
    /// A saved camera view instead of `camera` (as `ScreenshotRequest.bookmark`).
    bookmark: ?[]const u8 = null,
    /// The `.replay` to render, project-relative (or absolute from the
    /// command line); null captures one frame of the live world.
    replay: ?[]const u8 = null,
    /// Frames of the sequence per second of game time: 60 renders every fixed
    /// step, 30 every second one. Also the video's rate.
    fps: u32 = 60,
    /// Stop the sequence at this frame instead of the recording's last.
    until: ?u64 = null,
    /// Run ffmpeg over the sequence when it is on PATH (`capture.mp4` in `out/`).
    video: bool = true,
    /// Told after each picture of a replay how far it is.
    progress: ?CaptureProgress = null,
    /// For a still, as `ScreenshotRequest.lacks_light`.
    lacks_light: ?*bool = null,
};

/// Who hears how far a capture is (`zigame capture --progress`).
pub const CaptureProgress = struct {
    /// How a line of `zigame capture --progress` starts: `progress 120/300`.
    pub const line_prefix = "progress ";

    ctx: *anyopaque,
    reportFn: *const fn (ctx: *anyopaque, done: u64, total: u64) void,

    pub fn report(self: CaptureProgress, done: u64, total: u64) void {
        self.reportFn(self.ctx, done, total);
    }
};

/// What became of the video a sequence capture asked for.
pub const VideoStatus = enum {
    /// A still, or `video` was off.
    not_asked,
    /// No ffmpeg on PATH: the frames are there, the video is not.
    no_ffmpeg,
    written,
    /// ffmpeg ran and failed (its output is in the log); the frames are kept.
    failed,
};

/// What a capture wrote. Free with `Session.freeCaptureResult`.
pub const CaptureResult = struct {
    /// The still's absolute path, the sequence's folder, or the video file.
    path: []u8,
    /// Frames written: 1 for a still.
    frames: u32,
    /// A sequence's state digest per RENDERED frame, oldest first (each
    /// taken before that frame is stepped, as `replay` reports them); empty
    /// for a still.
    digests: []u64,
    /// The first rendered frame whose digest disagreed with the recording,
    /// or null when every checkpoint matched.
    diverged_frame: ?u64,
    /// What the recording said at `diverged_frame`.
    expected_digest: ?u64,
    video: VideoStatus,
    /// The video's absolute path when `video == .written`, else "". Asked for
    /// an `.mp4` with no ffmpeg to make it, this one ends in `.avi`.
    video_path: []u8,
};

/// A camera placed explicitly — what a renderer is handed to draw a saved view
/// (`ScreenshotRequest.bookmark`). Unit vectors; `up` perpendicular to
/// `forward`, which is what keeps a straight-down view from being NaN.
pub const CameraPose = struct {
    position: [3]f32,
    forward: [3]f32,
    up: [3]f32,
    orthographic: bool = false,
    /// Half-height of the view in metres, orthographic only.
    ortho_size: f32 = 10,
};

/// A fire-and-forget sound: no entity, no component, nothing to clean up —
/// the same one-shot `zigame.audio.play` fires from a script (docs/AUDIO.md).
pub const PlaySoundRequest = struct {
    /// Project-relative sound file, e.g. `assets/coin.wav` (WAV or OGG). May
    /// not escape the project.
    clip: []const u8,
    /// Linear gain: 0 is silence, 1 the file as recorded, 2 twice the amplitude.
    volume: f32 = 1,
    /// Speed and pitch together: 2 is an octave up and twice as fast.
    pitch: f32 = 1,
    /// Mix group, and so which volume slider: `sfx`, `music`, `ui` or `voice`.
    bus: []const u8 = "sfx",
    /// World position (metres, Y up, -Z forward) for a spatial one-shot; null
    /// mixes it flat, where the listener cannot affect it.
    position: ?[3]f32 = null,
};

/// A cue played in the running game (docs/NETWORKING.md → "Cues"), as a
/// script's `zigame.cue` plays one.
pub const PlayCueRequest = struct {
    /// `hit` for `cues/hit.cue.json`, or the path of a sound, a prefab or an effect file.
    name: []const u8,
    /// Whom it is about: it is played there, and its clip is theirs.
    entity: ?Entity = null,
    /// A place in the world, in the entity's stead; with neither, the origin.
    at: ?[3]f32 = null,
    /// Which way the effect's top points.
    normal: ?[3]f32 = null,
    /// What its dice start from; null rolls one.
    seed: ?u32 = null,
    /// The size of the effect.
    scale: f32 = 1,
};

// ─── Assets (docs/ASSETS.md) ─────────────────────────────────────────────────

/// What a file under `assets/` is. `material` (a `assets/materials/*.json`)
/// and `other` never come out of an IMPORT — a material file is authored, not
/// imported, and `other` is what `list_assets` calls a file the engine has no
/// reader for (a `.map` tilemap, a README, a `.blend` next to the export).
/// `hdri` is a Radiance `.hdr` panorama — a scene's sky (docs/ASSETS.md).
pub const AssetKind = enum { texture, model, sound, font, material, other, hdri };

/// What the caller asked an import to be: a kind, or `auto` (the extension
/// decides, and an extension the engine does not know is an error).
pub const AssetKindChoice = enum { auto, texture, model, sound, font, hdri };

/// Copy a file from anywhere into the project's `assets/` and, when asked, make
/// the entity that shows it.
pub const ImportAssetRequest = struct {
    /// The file to import: absolute, or relative to the caller's working
    /// directory. It lives OUTSIDE the project, so the `assets/` path rules do
    /// not apply to it.
    source_path: []const u8,
    kind: AssetKindChoice = .auto,
    /// World position for the entity the import makes. Null means "do not
    /// touch the world": the file is copied and nothing is spawned.
    place: ?[3]f32 = null,
    /// Put the asset ON this entity instead of spawning one (a texture becomes
    /// its `Material` base colour, a sound its `AudioSource` clip). Ignored for
    /// a font, which is a project-level thing.
    target: ?Entity = null,
    /// Commit the whole import as one checkpoint (the drop, the CLI command and
    /// the tool all do; a caller batching several imports turns it off and
    /// checkpoints once).
    checkpoint: bool = true,
    /// A model: stand it this many metres tall, through its sidecar `scale`
    /// (every use of the file, not one entity). Null lets the units ladder
    /// read centimetres and millimetres.
    fit_height: ?f32 = null,
    /// Where it came from and on what terms, recorded in `credits.json`.
    credit: AssetCredit = .{},
};

/// Where an asset came from and on what terms (docs/ASSETS.md → "Credits and
/// licences"): what `credits.json` records for a file or a kit's folder, and
/// what `CREDITS.md` and a packaged game's credits say. "" says nothing.
pub const AssetCredit = struct {
    /// What the work is called ("Platformer Kit").
    title: []const u8 = "",
    /// Who made it.
    author: []const u8 = "",
    /// Where it came from: a URL or a pack's name.
    source: []const u8 = "",
    /// An SPDX id or a spelling people type: `CC0`, `CC-BY 4.0`, `OFL`, `MIT`,
    /// `public-domain`, `own`, `custom` (docs/ASSETS.md lists them).
    license: []const u8 = "",
    /// The credit line the licence asks for, or a `custom` licence's terms.
    attribution: []const u8 = "",

    /// Nothing recorded.
    pub fn isEmpty(self: AssetCredit) bool {
        return self.title.len == 0 and self.author.len == 0 and self.source.len == 0 and self.license.len == 0 and self.attribution.len == 0;
    }
};

/// `import_assets`: many files, a folder or a ZIP into `assets/` in one call
/// and one checkpoint (docs/ASSETS.md → "Importing a kit").
pub const ImportAssetsRequest = struct {
    /// Files, folders and `.zip` archives: absolute, or relative to the
    /// caller's working directory. They live outside the project.
    sources: []const []const u8,
    /// The folder under `assets/` everything lands in; "" keeps each kit's own
    /// name and puts a loose file in its kind's folder.
    into: []const u8 = "",
    /// The kinds taken, comma-separated (`model,texture`); "" is every kind.
    /// A file a taken model names always comes.
    kinds: []const u8 = "",
    /// Only this folder inside a kit (`Models/GLB format`); "" is all of it.
    within: []const u8 = "",
    /// Stand every model taken this many metres tall (sidecar `scale`).
    fit_height: ?f32 = null,
    /// Recorded on each kit's folder (or each loose file) in `credits.json`.
    credit: AssetCredit = .{},
    /// One `edit:` checkpoint for the whole call.
    checkpoint: bool = true,
};

/// One file `import_assets` or `fetch_asset` brought in, or found there.
pub const ImportedAsset = struct {
    /// Project-relative, forward slashes.
    path: []const u8,
    /// `other` for a file a model needs that is no asset kind of its own (a
    /// `.bin`).
    kind: AssetKind,
    bytes: u64,
    /// The project already held these bytes: nothing was written.
    deduplicated: bool,
    /// Brought because a model names it.
    dependency: bool,
    /// A model's size in metres as it loads (its sidecar applied).
    size: ?[3]f32 = null,
    /// The scale the import wrote into a model's sidecar; 1 when none.
    scale: f32 = 1,
};

/// A file that did not come in, and why.
pub const SkippedAsset = struct {
    name: []const u8,
    reason: []const u8,
};

/// What `import_assets` or `fetch_asset` did. A refusal is an ANSWER
/// (`refused`), never an error, so the words reach whoever asked. Free with
/// `deinit`.
pub const ImportAssetsResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was imported ("" when the call ran).
    refused: []const u8 = "",
    /// Every kit folder files landed in (`assets/kenney_platformer-kit`).
    folders: []const []const u8 = &.{},
    files: []const ImportedAsset = &.{},
    skipped: []const SkippedAsset = &.{},
    warnings: []const []const u8 = &.{},
    /// The paths whose `credits.json` record this call wrote.
    credited: []const []const u8 = &.{},
    /// `fetch_asset`: the URL downloaded and how many bytes came.
    url: []const u8 = "",
    downloaded: u64 = 0,

    /// Free the answer (its arena).
    pub fn deinit(self: *ImportAssetsResult) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// `fetch_asset`: download one URL (a file or a ZIP of a kit) and import it
/// as `import_assets` does. The person is asked first (the tool is
/// `requires_user_interaction`); docs/PRIVACY.md lists the request.
pub const FetchAssetRequest = struct {
    /// `https://` only.
    url: []const u8,
    into: []const u8 = "",
    kinds: []const u8 = "",
    within: []const u8 = "",
    fit_height: ?f32 = null,
    credit: AssetCredit = .{},
    checkpoint: bool = true,
};

/// `credit_asset`: record where a file or a folder came from, or forget it.
pub const CreditAssetRequest = struct {
    /// A file, or a folder ending in `/`, under `assets/` ("" with `refresh`).
    path: []const u8 = "",
    credit: AssetCredit = .{},
    /// Forget the record instead.
    remove: bool = false,
    /// Write `CREDITS.md` again from `credits.json` and change nothing else.
    refresh: bool = false,
    checkpoint: bool = true,
};

// ─── Sounds and music made for the game (docs/AUDIO.md → "Making sounds and music") ───

/// `make_sound`: a sound effect made by the engine's own synthesiser
/// (`sound_design/sfx.zig`) from a preset and parameters, written as a WAV
/// under `assets/` with its recipe beside it (`<file>.recipe.json`) and a
/// `credits.json` record (licence `own`), as ONE `edit:` checkpoint. With
/// `preview` it is only played through the session's mixer: no file under
/// `assets/`, no recipe, no credit, no checkpoint.
pub const MakeSoundRequest = struct {
    /// A preset (`jump`, `coin`, … `sound_design.sfx.Preset`); "" with `from`
    /// keeps the recipe's own parameters.
    preset: []const u8 = "",
    /// The preset's variation (0 is its middle). With `from` and no preset: a
    /// new variation of the preset the recipe started from.
    seed: ?u32 = null,
    /// Parameters set over the preset, a JSON object (`{"frequency": 520}`);
    /// "" for none.
    params: []const u8 = "",
    /// Where under `assets/` to write it (a `.wav`); "" picks
    /// `assets/sounds/<preset>.wav`, then `_2`, `_3`… A path that holds a file
    /// `make_sound` did not make is refused.
    path: []const u8 = "",
    /// Make a made sound again from its recipe (`params` over it), in place.
    from: []const u8 = "",
    /// Play it through the session's mixer instead of saving it.
    preview: bool = false,
    checkpoint: bool = true,
};

/// `make_music`: a looping track made by the engine's composer
/// (`sound_design/music.zig`) — a mood, a key, a tempo, bars and instruments,
/// deterministic from a seed — written as a stereo WAV under `assets/` with
/// its recipe, its import sidecar (`loop_start`, so `Music` loops past the
/// intro) and a `credits.json` record, as ONE `edit:` checkpoint. With
/// `preview` it is only played.
pub const MakeMusicRequest = struct {
    /// calm, upbeat, tense, heroic, chiptune, ambient, playful, mysterious; ""
    /// with `from` keeps the recipe's, else `upbeat`.
    mood: []const u8 = "",
    /// `C`, `F#`, `Bb minor`, `D dorian`… ("" the mood's).
    key: []const u8 = "",
    tempo: ?f32 = null,
    bars: ?u32 = null,
    intro_bars: ?u32 = null,
    seed: ?u32 = null,
    /// The instruments that play, comma-separated from melody, bass, pads,
    /// drums, arpeggio ("" the mood's).
    instruments: []const u8 = "",
    /// The melody's wave: square, saw, triangle, sine, noise ("" the mood's).
    lead: []const u8 = "",
    volume: ?f32 = null,
    /// More parameters as a JSON object, set last.
    params: []const u8 = "",
    /// Where under `assets/` (a `.wav`); "" picks `assets/music/<mood>.wav`.
    path: []const u8 = "",
    /// Make a made track again from its recipe, the rest over it, in place.
    from: []const u8 = "",
    preview: bool = false,
    checkpoint: bool = true,
};

/// What `make_sound` or `make_music` made. A refusal is an ANSWER
/// (`refused`), never an error. Free with `deinit`.
pub const MadeAudio = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was made ("" when it ran).
    refused: []const u8 = "",
    /// The file written (a preview's lives under `.zigame/sound_design/`).
    path: []const u8 = "",
    /// Its recipe sidecar ("" for a preview).
    recipe: []const u8 = "",
    /// A track's import sidecar, which carries `loop_start` ("" when none).
    import_settings: []const u8 = "",
    /// The preset (a sound) or the mood (a track).
    preset: []const u8 = "",
    seed: u32 = 0,
    /// Every parameter it was made from, as a JSON object (what the recipe
    /// holds).
    params: []const u8 = "{}",
    /// Seconds heard (a sound) or the file's length (a track).
    seconds: f32 = 0,
    peak: f32 = 0,
    rms: f32 = 0,
    /// A sound's pitch near its start and its end, Hz; 0 where it is noise.
    start_hz: f32 = 0,
    end_hz: f32 = 0,
    /// A track's key ("C major"), tempo as played, bars, intro, loop start
    /// (seconds) and the chords of its first bars ("C G Am F").
    key: []const u8 = "",
    tempo: f32 = 0,
    bars: u32 = 0,
    intro_bars: u32 = 0,
    loop_start: f32 = 0,
    chords: []const u8 = "",
    bytes: u64 = 0,
    /// True when it replaced a made file (from `from` or its path).
    remade: bool = false,
    /// True when `credits.json` now records it.
    credited: bool = false,
    /// True when a preview went to the session's mixer.
    played: bool = false,
    warnings: []const []const u8 = &.{},

    /// Free the answer (its arena).
    pub fn deinit(self: *MadeAudio) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// What an import did. Free with `Session.freeImportResult`.
pub const ImportResult = struct {
    /// Project-relative path of the file in the project, forward slashes:
    /// `assets/models/crate.glb`.
    asset_path: []const u8,
    kind: AssetKind,
    /// The entity the import made or changed, or null when it only copied a
    /// file (no `place`, no `target`, or a font).
    entity: ?Entity,
    /// The entity's name ("" when there is none).
    entity_name: []const u8,
    /// True when the project already held these exact bytes: nothing was
    /// copied and `asset_path` is the file that was already there.
    deduplicated: bool,
    /// Things worth saying out loud: a model scaled from millimetres, a sheet
    /// whose grid was detected, a format the renderer cannot read.
    warnings: []const []const u8,
    /// A model's size in metres as it loads (its sidecar applied).
    size: ?[3]f32 = null,
    /// The scale the import wrote into a model's sidecar; 1 when none.
    scale: f32 = 1,
};

/// One file under `assets/`, as the `/assets` sheet and `zigame asset ls` show it.
pub const AssetSummary = struct {
    /// Project-relative, forward slashes.
    path: []const u8,
    kind: AssetKind,
    bytes: u64,
    /// How often the project names it, for certain or maybe. 0 means nothing
    /// points at this file — the count `zigame asset rm` refuses on when it is
    /// not 0.
    used_by: u32,
    /// A `<file>.import.json` sits next to it.
    has_settings: bool,
    /// The licence `credits.json` records for it (its own record or its
    /// folder's), "" when none does. Owned like `path`.
    license: []const u8 = "",
    /// Who made it, as recorded ("" when nobody recorded it).
    author: []const u8 = "",
    /// Where it came from, as recorded.
    source: []const u8 = "",
    /// The engine made it (`make_sound`, `make_music`): a `<file>.recipe.json`
    /// sits beside it and `from` makes it again.
    made: bool = false,
    /// Nothing names it for certain: a name that is put together as the game
    /// runs fits it, a text has its name without its folder, or a file could
    /// not be read.
    may_be_used: bool = false,
    /// The first place that names it, or may: "scripts/shop.lua:12". ""
    /// when none does. Owned like `path`.
    used_in: []const u8 = "",
};

/// Delete a file from `assets/`.
pub const RemoveAssetRequest = struct {
    /// Project-relative path (the `assets/` prefix may be omitted).
    path: []const u8,
    /// Delete it even though something still references it. Without this a
    /// used asset is refused, which is the whole point of the `used_by` count.
    force: bool = false,
};

/// One mix bus, the volume it is at and what it is putting out right now
/// (`docs/AUDIO.md` -> "Buses", "Meters").
pub const BusVolume = struct {
    /// `master`, `sfx`, `music`, `ui`, `voice`, or one the project declares.
    name: []const u8,
    /// Linear gain: 0 is silence, 1 is the file as recorded.
    volume: f32,
    /// The strip's meter: root-mean-square of its last 50 ms, linear (1 is
    /// full scale). `master` is the whole mix. 0 when nothing plays.
    rms: f32 = 0,
    /// The loudest sample of those 50 ms.
    peak: f32 = 0,
};

/// What `set_bus_volume` writes.
pub const SetBusVolumeRequest = struct {
    /// Which bus. `master` is the multiplier over all the others.
    bus: []const u8,
    /// The new linear gain, 0 or more.
    volume: f32,
};
