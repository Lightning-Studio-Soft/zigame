//! **A time line, as a file** (docs/STORY.md → "Time lines"):
//! `timelines/<name>.timeline.json`, played by an entity's `Timeline`.
//!
//! ```json
//! {
//!   "length": 12,
//!   "shots": [
//!     { "at": 0, "name": "yard", "position": [0, 6, 14], "look_at": "Gate" },
//!     { "at": 4, "name": "close", "frame": ["Guard"], "size": "close" },
//!     { "at": 10, "camera": "game", "blend": 2 }
//!   ],
//!   "keys": [
//!     { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0] },
//!     { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] }
//!   ],
//!   "clips": [ { "at": 4, "entity": "Guard", "clip": "Wave" } ],
//!   "sounds": [ { "at": 2, "sound": "assets/sfx/gate.wav", "entity": "Gate" } ],
//!   "lines": [ { "at": 5, "for": 3, "who": "Guard", "text": "@guard.welcome" } ],
//!   "events": [ { "at": 4, "event": "gate_open" } ]
//! }
//! ```
//!
//! Every list holds one kind of thing and every row says when (`at`), so a
//! person reads a file in a minute and a key is one row to add, move or take
//! out. Times are seconds; a file with `fps` counts every one of its times in
//! frames at that rate instead.
//!
//! **What a file says is a function of the clock and nothing else.** A track
//! holds its first key before it and its last key after; everything on a row
//! (`ease`, `blend`, `fade`) says how the picture gets INTO that row. There is
//! no "from wherever it is now", so the same moment is the same picture
//! played, skipped, scrubbed, loaded from a save or joined late.
//!
//! This file is the format and its reader. `timeline_plan.zig` puts the time
//! lines inside it in their place and groups the keys into tracks;
//! `timeline_eval.zig` says what the plan is at a moment.
const std = @import("std");
const story_json = @import("story_json.zig");
const Ease = @import("ease.zig").Ease;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Diag = story_json.Diag;
pub const ParseError = story_json.Error;

/// The folder time lines live in.
pub const folder = "timelines";
/// What a time line's file name ends with.
pub const extension = ".timeline.json";
/// Largest file read.
pub const max_bytes: usize = 1024 * 1024;
/// Most rows of all kinds in one file.
pub const max_rows: usize = 20_000;
/// Most bytes said at once: what a widget holds.
pub const max_words: usize = @import("../components/ui_common.zig").max_text_len;
/// Longest time line, seconds.
pub const max_length: f64 = 3600;
/// Largest time a row may give, in the file's own unit (an hour at 240 frames a second).
const max_time: f64 = max_length * 240;

/// What a key sets its field to.
pub const KeyValue = union(enum) {
    number: f64,
    flag: bool,
    /// Text, a choice by its name, or an entity by its name.
    text: []const u8,
    /// Two, three or four numbers: a vector, a colour, a rotation (three are
    /// degrees about X, Y and Z, four are the quaternion).
    lanes: Lanes,

    pub const Lanes = struct { values: [4]f32 = @splat(0), count: u8 = 0 };

    pub const kind_words = "number | true | \"text\" | [numbers]";

    pub fn readJson(reader: *story_json.Reader, value: Value) story_json.Error!KeyValue {
        switch (value) {
            .bool => |flag| return .{ .flag = flag },
            .string => return .{ .text = try reader.readValue([]const u8, value, null) },
            .array => |array| {
                const count = array.items.len;
                if (count < 2 or count > 4) return reader.refuse("is a list of {d}; a vector has 2, 3 or 4 numbers", .{count});
                var lanes: Lanes = .{ .count = @intCast(count) };
                for (array.items, 0..) |item, index| {
                    const mark = reader.enter("[{d}]", .{index});
                    lanes.values[index] = try reader.readValue(f32, item, null);
                    reader.leave(mark);
                }
                return .{ .lanes = lanes };
            },
            .integer, .float, .number_string => return .{ .number = try reader.readValue(f64, value, null) },
            else => return reader.refuse("must be a number, true or false, text, or a list of 2 to 4 numbers", .{}),
        }
    }
};

/// How much of the actors a framing shot shows.
pub const Size = enum {
    /// The whole place, the actors small in it.
    wide,
    /// Head to feet.
    full,
    /// From the waist up.
    medium,
    /// Head and shoulders.
    close,
    /// The face alone.
    detail,
};

/// One camera set-up, on until the next shot starts.
pub const Shot = struct {
    at: f64 = 0,
    /// What it is called: `strip`, `seek` and messages name it.
    name: []const u8 = "",
    /// What the shot is, in words. Nothing reads it but people and agents.
    note: []const u8 = "",
    /// Seconds to glide over from the shot before; 0 cuts.
    blend: f64 = 0,
    /// How the glide starts and stops.
    ease: Ease = .smooth,

    /// `game` is the player's own camera; any other name is an entity with a
    /// `Camera`, and the shot is what that camera sees.
    camera: []const u8 = "",
    /// Where the camera stands.
    position: ?[3]f32 = null,
    /// Ride on this entity: `position`, `points` and `rotation` are from it, and
    /// turn with it. Alone, the camera is where it is.
    on: []const u8 = "",
    /// Travel through these places, in a smooth line.
    points: []const [3]f32 = &.{},
    /// Keep these actors in the picture: the camera finds its own place.
    frame: []const []const u8 = &.{},
    /// How much of them.
    size: Size = .medium,
    /// Degrees round them: 0 looks one actor in the face, 90 is its left side,
    /// 180 its back. With two actors, 0 looks from the second towards the first.
    side: ?f32 = null,
    /// Look past this one's shoulder at the actors in `frame`.
    over: []const u8 = "",
    /// Metres above the actors' eyes the camera stands.
    height: f32 = 0,

    /// Look at this entity, wherever it goes.
    look_at: []const u8 = "",
    /// Look at this place.
    look_point: ?[3]f32 = null,
    /// Added to where it looks: `[0, 1.5, 0]` is a head, not feet.
    look_offset: [3]f32 = .{ 0, 0, 0 },
    /// Turned this way: degrees about X (up and down), Y (round) and Z (tilt).
    rotation: ?[3]f32 = null,

    /// Seconds the travel and the zoom take; the whole shot when left out.
    seconds: ?f64 = null,
    /// How the travel and the zoom start and stop.
    travel: Ease = .smooth,

    /// Degrees of view, top to bottom.
    fov: ?f32 = null,
    /// Zoom to this by the end of `seconds`.
    fov_end: ?f32 = null,
    /// How much closer than the shot shows without it: 2 shows half as much.
    /// What a flat camera, which has no angle of view, zooms with.
    zoom: ?f32 = null,
    zoom_end: ?f32 = null,
    /// Degrees of tilt.
    roll: f32 = 0,
    /// Keep this entity sharp, and blur what is nearer and further.
    focus: []const u8 = "",
    /// Keep this many metres away sharp.
    focus_distance: ?f32 = null,
    /// How blurred the rest gets.
    blur: f32 = 0.5,
    /// How much the camera sways, as if somebody held it.
    handheld: f32 = 0,

    pub const times = .{ "at", "blend", "seconds" };
    pub const ranges = .{
        .at = .{ 0, max_time },
        .blend = .{ 0, max_time },
        .seconds = .{ 0, max_time },
        .side = .{ -360, 360 },
        .height = .{ -100, 100 },
        .fov = .{ 1, 170 },
        .fov_end = .{ 1, 170 },
        .zoom = .{ 0.02, 50 },
        .zoom_end = .{ 0.02, 50 },
        .roll = .{ -360, 360 },
        .focus_distance = .{ 0.05, 10_000 },
        .blur = .{ 0, 1 },
        .handheld = .{ 0, 4 },
    };
    pub const most = .{ .points = @import("camera_path.zig").max_points, .frame = @import("camera_rig.zig").max_framed };
    pub const about = .{
        .at = "when it starts",
        .blend = "seconds to glide over from the shot before; 0 cuts",
        .ease = "how the glide starts and stops",
        .camera = "game (the player's own camera) or an entity with a Camera",
        .position = "where the camera stands",
        .on = "ride on this entity: position, points and rotation are from it and turn with it; alone, where it is",
        .points = "travel through these places in a smooth line",
        .frame = "keep these actors in the picture; the camera finds its own place",
        .size = "how much of them it shows",
        .side = "degrees round them: 0 their face, 90 their left side, 180 their back; two actors: from the line between them",
        .over = "look past this one's shoulder at frame",
        .height = "metres above their eyes",
        .look_at = "look at this entity, wherever it goes",
        .look_point = "look at this place",
        .look_offset = "added to where it looks",
        .rotation = "turned this way, degrees about X, Y and Z",
        .seconds = "how long the travel and the zoom take; the whole shot when left out",
        .travel = "how they start and stop",
        .fov = "degrees of view, top to bottom",
        .fov_end = "zoom to this",
        .zoom = "how much closer: 2 shows half as much (for flat cameras too)",
        .zoom_end = "zoom to this",
        .focus = "keep this entity sharp and blur the rest",
        .focus_distance = "keep this many metres away sharp",
        .blur = "how blurred the rest gets",
        .handheld = "how much it sways, as if held by hand; 1 is a steady person",
    };

    /// The player's own camera.
    pub const game_camera = "game";

    pub fn isGame(self: *const Shot) bool {
        return std.mem.eql(u8, self.camera, game_camera);
    }

    /// Whether it is the player's camera as the game has it, with nothing of the
    /// shot's own: once that is on, the picture is the player's again.
    pub fn givesBack(self: *const Shot) bool {
        return self.isGame() and self.fov == null and self.fov_end == null and self.zoom == null and self.zoom_end == null and
            self.roll == 0 and self.handheld == 0 and self.focus.len == 0 and self.focus_distance == null;
    }
};

/// One value of one field of one entity, at one time.
pub const Key = struct {
    at: f64 = 0,
    entity: []const u8 = "",
    /// `Component.field`: `Transform.position`, `Light.intensity`.
    field: []const u8 = "",
    value: KeyValue = .{ .number = 0 },
    /// How the field gets here from the key before.
    ease: Ease = .smooth,
    /// The same, drawn: the two handles `x1, y1, x2, y2`.
    curve: ?[4]f32 = null,

    pub const required = [_][]const u8{ "entity", "field", "value" };
    pub const times = .{"at"};
    pub const ranges = .{ .at = .{ 0, max_time }, .curve = .{ -4, 4 } };
    pub const about = .{
        .at = "when the field has this value",
        .field = "Component.field, as in a scene",
        .value = "what it is set to; a rotation takes three degrees or a quaternion",
        .ease = "how it gets here from the key before",
        .curve = "the same, drawn: two handles x1, y1, x2, y2",
    };
};

/// A character plays a clip.
pub const Clip = struct {
    at: f64 = 0,
    entity: []const u8 = "",
    /// An `AnimationLayers` row; the `Animator` when left out.
    layer: []const u8 = "",
    clip: []const u8 = "",
    /// Seconds the clip before fades out over.
    fade: f64 = 0.2,
    speed: f32 = 1,
    loop: bool = false,
    /// Seconds into the clip it starts.
    from: f64 = 0,

    pub const required = [_][]const u8{ "entity", "clip" };
    pub const times = .{ "at", "fade", "from" };
    pub const ranges = .{ .at = .{ 0, max_time }, .fade = .{ 0, max_time }, .speed = .{ -20, 20 }, .from = .{ 0, max_time } };
    pub const about = .{
        .layer = "an AnimationLayers row; the Animator when left out",
        .clip = "the clip's name in the model",
        .fade = "seconds the clip before fades out over",
        .from = "seconds into the clip it starts",
    };
};

/// Which volume in the settings a sound answers to.
pub const Bus = enum { sfx, voice, ui, music };

/// A sound, once.
pub const Sound = struct {
    at: f64 = 0,
    sound: []const u8 = "",
    volume: f32 = 1,
    pitch: f32 = 1,
    bus: Bus = .sfx,
    /// Heard from where this entity is.
    entity: []const u8 = "",

    pub const required = [_][]const u8{"sound"};
    pub const times = .{"at"};
    pub const ranges = .{ .at = .{ 0, max_time }, .volume = .{ 0, 4 }, .pitch = .{ 0.05, 20 } };
    pub const about = .{ .sound = "the file, from the project's folder", .bus = "the volume setting it answers to", .entity = "heard from where this entity is" };
};

/// Music from here on.
pub const Music = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    /// The file; left out, the music stops.
    music: []const u8 = "",
    volume: f32 = 1,
    /// Seconds it takes to come in, and the music before to go.
    fade: f64 = 1,

    pub const times = .{ "at", "for", "fade" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .volume = .{ 0, 4 }, .fade = .{ 0, max_time } };
    pub const about = .{ .music = "the file; left out, the music stops", .@"for" = "how long; until the next row when left out", .fade = "seconds it takes to come in" };
};

/// An entity's effect or particles, on for a while.
pub const Effect = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    /// An entity with an `Effect` or a `ParticleEmitter`.
    entity: []const u8 = "",
    /// This many particles at once when it starts.
    burst: u32 = 0,

    pub const required = [_][]const u8{"entity"};
    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .burst = .{ 0, 10_000 } };
    pub const about = .{ .entity = "an entity with an Effect or a ParticleEmitter", .@"for" = "how long it is on; to the end when left out, 0 with burst for the burst alone", .burst = "this many particles at once when it starts; with for 0 an Effect plays once from its start, to its own end" };
};

/// Something the game is told.
pub const Event = struct {
    at: f64 = 0,
    /// What `zigame.on` and a reaction's event name match.
    event: []const u8 = "",
    number: f64 = 0,
    /// The entity it is about; the time line's own when left out.
    entity: []const u8 = "",

    pub const required = [_][]const u8{"event"};
    pub const times = .{"at"};
    pub const ranges = .{ .at = .{ 0, max_time } };
    pub const about = .{ .event = "what zigame.on and a reaction hear", .number = "a number it carries", .entity = "the entity it is about; the time line's own when left out" };
};

/// The picture shakes.
pub const Shake = struct {
    at: f64 = 0,
    @"for": f64 = 0.5,
    /// Metres at its strongest.
    strength: f32 = 0.15,

    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .strength = .{ 0, 10 } };
    pub const about = .{ .@"for" = "how long until it has died away", .strength = "metres at its strongest" };
};

/// A screen of the project, up for a while.
pub const Screen = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    screen: []const u8 = "",

    pub const required = [_][]const u8{"screen"};
    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time } };
    pub const about = .{ .screen = "its name in the scene's Screens", .@"for" = "how long; to the end when left out" };
};

/// Somebody says something.
pub const Line = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    /// Who says it: the name shown before the words, `@key` for one in strings.json.
    who: []const u8 = "",
    /// The words, `@key` for one in strings.json.
    text: []const u8 = "",
    /// The recording.
    voice: []const u8 = "",
    /// Who the voice is heard from.
    entity: []const u8 = "",
    volume: f32 = 1,

    pub const required = [_][]const u8{"text"};
    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .volume = .{ 0, 4 } };
    pub const longest = .{ .who = max_words, .text = max_words };
    pub const about = .{ .who = "the name before the words; @key for one in strings.json", .text = "the words; @key for one in strings.json", .@"for" = "how long; long enough to read when left out", .voice = "the recording", .entity = "who the voice is heard from" };
};

/// The picture fades to or from a colour.
pub const Fade = struct {
    at: f64 = 0,
    @"for": f64 = 1,
    /// How much of the picture the colour covers when it starts, 0 to 1.
    from: f32 = 0,
    /// And when it is done; it stays so until the next fade.
    to: f32 = 1,
    color: [3]f32 = .{ 0, 0, 0 },

    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .from = .{ 0, 1 }, .to = .{ 0, 1 }, .color = .{ 0, 1 } };
    pub const about = .{ .from = "how much the colour covers at the start: 1 is all", .to = "and at the end; it stays so until the next fade" };
};

/// Somebody who is there for the time line alone.
pub const Actor = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    /// What other rows call it.
    name: []const u8 = "",
    prefab: []const u8 = "",
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [3]f32 = .{ 0, 0, 0 },
    /// It stays when the time line is over.
    keep: bool = false,

    pub const required = [_][]const u8{ "name", "prefab" };
    pub const times = .{ "at", "for" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time } };
    pub const about = .{ .name = "what other rows call it", .prefab = "prefabs/<name>.json", .rotation = "degrees about X, Y and Z", .@"for" = "how long; to the end when left out", .keep = "it stays when the time line is over" };
};

/// Another time line, inside this one.
pub const Inner = struct {
    at: f64 = 0,
    @"for": ?f64 = null,
    timeline: []const u8 = "",
    speed: f32 = 1,
    /// Seconds into it where it starts.
    from: f64 = 0,
    /// Play it again and again for as long as `for` says.
    loop: bool = false,

    pub const required = [_][]const u8{"timeline"};
    pub const times = .{ "at", "for", "from" };
    pub const ranges = .{ .at = .{ 0, max_time }, .@"for" = .{ 0, max_time }, .speed = .{ 0.05, 20 }, .from = .{ 0, max_time } };
    pub const about = .{ .timeline = "timelines/<name>.timeline.json", .@"for" = "how long; its own length when left out", .from = "seconds into it where it starts", .loop = "again and again for as long as for says" };
};

/// A conversation starts.
pub const Talk = struct {
    at: f64 = 0,
    talk: []const u8 = "",
    /// The clock stands still until it is over.
    wait: bool = true,

    pub const required = [_][]const u8{"talk"};
    pub const times = .{"at"};
    pub const ranges = .{ .at = .{ 0, max_time } };
    pub const about = .{ .talk = "talks/<name>.talk.json", .wait = "the clock stands still until it is over" };
};

/// One file, as written: every list sorted by time once `parse` is done with it.
pub const File = struct {
    /// What it is, in words.
    note: []const u8 = "",
    /// When it is over. Left out, that is when the last thing in it is.
    length: ?f64 = null,
    /// Every time in the file counts frames at this rate; seconds when left out.
    fps: ?f32 = null,
    /// Width by height of the picture: 2.39 puts dark bars above and below it.
    bars: ?f32 = null,
    /// The game's own screens and labels stay on the picture while it films.
    hud: bool = false,
    shots: []const Shot = &.{},
    keys: []const Key = &.{},
    clips: []const Clip = &.{},
    sounds: []const Sound = &.{},
    music: []const Music = &.{},
    effects: []const Effect = &.{},
    events: []const Event = &.{},
    shakes: []const Shake = &.{},
    screens: []const Screen = &.{},
    lines: []const Line = &.{},
    fades: []const Fade = &.{},
    actors: []const Actor = &.{},
    timelines: []const Inner = &.{},
    talks: []const Talk = &.{},

    pub const ranges = .{ .length = .{ 0, max_time }, .fps = .{ 1, 240 }, .bars = .{ 0.4, 4 } };
    pub const about = .{
        .note = "what it is, in words",
        .length = "when it is over; when the last thing in it is, when left out",
        .fps = "every time in the file is a frame number at this rate; seconds when left out",
        .bars = "width by height of the picture: 2.39 puts dark bars above and below",
        .hud = "the game's own screens and labels stay up while it films",
        .shots = "camera set-ups, each on until the next",
        .keys = "fields of entities, set at a time",
        .clips = "characters play clips",
        .sounds = "sounds, once",
        .music = "music from here on",
        .effects = "particle emitters, on for a while",
        .events = "things the game is told (zigame.on, reactions)",
        .shakes = "the picture shakes",
        .screens = "screens up for a while",
        .lines = "somebody says something: the subtitle and the voice",
        .fades = "to or from black, or a colour",
        .actors = "prefabs that are there for the time line alone",
        .timelines = "other time lines inside this one",
        .talks = "conversations (talks/<name>.talk.json)",
    };
};

/// The lists of a `File`, in the order everything that walks them uses.
pub const lists = .{ "shots", "keys", "clips", "sounds", "music", "effects", "events", "shakes", "screens", "lines", "fades", "actors", "timelines", "talks" };

/// Read a time line. Everything in the result lives on `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!File {
    const value = try story_json.parseText(arena, text, max_bytes, diag);
    return parseValue(arena, value, diag);
}

/// `parse`, from JSON that is already read.
pub fn parseValue(arena: Allocator, value: Value, diag: *Diag) ParseError!File {
    if (value != .object) {
        diag.set("a time line is an object with length, shots, keys, sounds and so on", .{});
        return error.InvalidJson;
    }
    var rows: usize = 0;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* == .array) rows += entry.value_ptr.array.items.len;
    }
    if (rows > max_rows) {
        diag.set("{d} rows; a file holds at most {d}", .{ rows, max_rows });
        return error.InvalidField;
    }
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    var file = try reader.read(File, value);
    settle(&file);
    return file;
}

/// Turn a file as written into one the engine reads: every time in seconds,
/// every list in the order of time (rows at one time keep the file's order).
fn settle(file: *File) void {
    const unit: f64 = if (file.fps) |fps| 1.0 / @as(f64, fps) else 1;
    if (file.length) |length| file.length = length * unit;
    inline for (lists) |list| {
        const Row = std.meta.Child(@FieldType(File, list));
        // The rows were allocated by the reader a moment ago; nobody else has them.
        const rows: []Row = @constCast(@field(file, list));
        if (unit != 1) {
            for (rows) |*row| {
                inline for (Row.times) |time| {
                    const Field = @FieldType(Row, time);
                    if (Field == ?f64) {
                        if (@field(row, time)) |frames| @field(row, time) = frames * unit;
                    } else {
                        @field(row, time) = @field(row, time) * unit;
                    }
                }
            }
        }
        std.sort.block(Row, rows, {}, struct {
            fn earlier(_: void, first: Row, second: Row) bool {
                return first.at < second.at;
            }
        }.earlier);
    }
}

/// When the last thing written in the file is over. A time line inside it with no
/// `for` counts from where it starts: how long it is, its own file says
/// (`timeline_plan.zig`).
pub fn lastMoment(file: *const File) f64 {
    var last: f64 = 0;
    inline for (lists) |list| {
        const Row = std.meta.Child(@FieldType(File, list));
        for (@field(file, list)) |row| {
            var end = row.at;
            if (@hasField(Row, "for")) {
                if (@FieldType(Row, "for") == ?f64) {
                    end += row.@"for" orelse 0;
                } else {
                    end += row.@"for";
                }
            }
            if (Row == Line and row.@"for" == null) end += readingTime(row.text);
            if (Row == Shot) end += row.blend + (row.seconds orelse 0);
            last = @max(last, end);
        }
    }
    return last;
}

/// Seconds a line that gives no time of its own stays: a moment to look down,
/// then fifteen letters a second. A `@key` stays the same time in every
/// language: how long a time line is may not depend on who is watching it.
pub fn readingTime(text: []const u8) f64 {
    if (std.mem.startsWith(u8, text, "@")) return 3;
    const letters = std.unicode.utf8CountCodepoints(text) catch text.len;
    return std.math.clamp(0.8 + @as(f64, @floatFromInt(letters)) / 15.0, 1.4, 8.0);
}

/// The format in words, one line a key: what `zigame timeline <p> fields` says.
pub fn describe(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("A time line (timelines/<name>.timeline.json) has:\n");
    try story_json.describe(writer, File, "  ");
    inline for (lists) |list| {
        try writer.print("\nEach row of {s} has:\n", .{list});
        try story_json.describe(writer, std.meta.Child(@FieldType(File, list)), "  ");
    }
}

test {
    _ = @import("timeline_file_tests.zig");
}
