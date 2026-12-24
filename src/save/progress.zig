//! **The player's progress** — `progress.json`, beside the saved games
//! (docs/PROJECT_FORMAT.md -> "Levels and progression").
//!
//! What a player earned and chose, kept across quitting: which levels they
//! completed with their best time and best score, their options (each
//! bus's volume, full screen or not, whether what moves on the screens keeps
//! still, the language), and where they put the game's windows.
//!
//! ```json
//! {
//!   "zigame_progress": 1,
//!   "levels": [
//!     { "scene": "scenes/level1.json", "completed": true, "best_time": 41.25, "best_score": 12 }
//!   ],
//!   "settings": { "volume": { "master": 1, "music": 0.6 }, "fullscreen": true, "still": true, "language": "de" },
//!   "windows": [ { "screen": "bag", "window": "Bag", "offset": [120, -40] } ]
//! }
//! ```
//!
//! **Not a save slot.** A save (`save.zig`) is a point in ONE playthrough the
//! player picks from a list; progress is the player's, one file, read when the
//! game starts and written whenever it changes. It lives where the saves live
//! — `saves/` under a project somebody is working on, the per-user data
//! directory for a packaged game (`paths.zig`) — under the one name no slot may
//! have (`save.slotIsValid` refuses `progress`), so the slot picker never
//! lists it.
//!
//! **Keyed by scene file, not by level name.** A level's name is what a menu
//! says and changes with a translation; its scene is its identity, and
//! `rename_scene` rewrites the file like it rewrites a save.
//!
//! **Deterministic bytes.** Levels sorted by scene, buses by name, no clock:
//! the same progress writes the same file, so a test asserts on it and a
//! `git diff` of one reads. Pure: no I/O here; the Session reads and writes
//! the file (`ops/gameflow_ops.zig`).
const std = @import("std");
const formats = @import("../project/formats.zig");
const WindowPlaces = @import("../ui/window_places.zig").WindowPlaces;
const Tag = @import("../ui/languages.zig").Tag;
const Resolution = @import("../project/rendering_settings.zig").Resolution;

const Stringify = std.json.Stringify;
const Value = std.json.Value;

/// The document's number: an older one is brought to it as it is read
/// (`project/formats.zig`).
pub const version: u32 = formats.released(.progress);

/// The file, in the save folder.
pub const file_name = "progress.json";

/// The slot name it would be as a save: refused as one (`save.slotIsValid`).
pub const reserved_slot = "progress";

/// Largest file `parse` reads.
pub const max_bytes: usize = 256 * 1024;

/// How many level records one player keeps (every level of every list a game
/// has ever had: a renamed level leaves its old record behind until reset).
pub const max_levels: usize = 64;

/// Longest scene path a record holds.
pub const max_scene_len: usize = 127;

/// How many volumes one player keeps: the eight buses and `master`.
pub const max_volumes: usize = 9;

/// Longest bus name (`audio/buses.zig`'s limit).
pub const max_bus_len: usize = 15;

pub const Error = error{
    /// The file is not a progress document.
    NotProgress,
    /// Written by a newer engine than this one.
    UnsupportedVersion,
    OutOfMemory,
};

/// One level a player has played.
pub const LevelRecord = struct {
    scene: [max_scene_len + 1]u8 = @splat(0),
    scene_len: u8 = 0,
    /// Finished at least once.
    completed: bool = false,
    /// The fastest completion, in seconds of play; null before the first.
    best_time: ?f64 = null,
    /// The highest score a completion recorded; null when none did.
    best_score: ?f64 = null,

    pub fn getScene(self: *const LevelRecord) []const u8 {
        return self.scene[0..self.scene_len];
    }
};

/// One bus's volume as the player set it: a share of the mix the game was
/// made with (1 is as the project says it starts, 0 is silent).
pub const Volume = struct {
    bus: [max_bus_len + 1]u8 = @splat(0),
    bus_len: u8 = 0,
    level: f32 = 1,

    pub fn getBus(self: *const Volume) []const u8 {
        return self.bus[0..self.bus_len];
    }
};

/// What a completion changed, for the trace and the screens.
pub const Completion = struct {
    /// The first time this level was completed.
    first: bool = false,
    /// This run's time beat the best (or there was none).
    best_time: bool = false,
    /// This run's score beat the best (or there was none).
    best_score: bool = false,
};

/// Everything a player has earned and chosen.
pub const Progress = struct {
    levels: [max_levels]LevelRecord = @splat(.{}),
    level_count: u8 = 0,
    volumes: [max_volumes]Volume = @splat(.{}),
    volume_count: u8 = 0,
    /// The player chose full screen (true) or a window (false); null is the
    /// project's own `window.fullscreen`.
    fullscreen: ?bool = null,
    /// How large the player has the scene drawn against the screen; null is
    /// the project's own `rendering.resolution.scale`.
    render_scale: ?f32 = null,
    /// The frame rate the player has that scale held for, 0 for none; null is
    /// the project's own `rendering.resolution.frame_rate`.
    frame_rate: ?f32 = null,
    /// They want what moves on the screens to keep still, or not; null is what the
    /// machine says.
    still: ?bool = null,
    /// The language they chose; null is what their machine asks for.
    language: ?Tag = null,
    /// Where they put the game's windows.
    windows: WindowPlaces = .{},

    pub fn records(self: *const Progress) []const LevelRecord {
        return self.levels[0..@min(self.level_count, max_levels)];
    }

    pub fn volumeList(self: *const Progress) []const Volume {
        return self.volumes[0..@min(self.volume_count, max_volumes)];
    }

    /// Nothing earned and nothing chosen: what a first launch reads.
    pub fn isEmpty(self: *const Progress) bool {
        return self.level_count == 0 and self.volume_count == 0 and self.fullscreen == null and self.render_scale == null and self.frame_rate == null and
            self.still == null and self.language == null and self.windows.isEmpty();
    }

    /// The record for a level's scene, or null when it was never completed.
    pub fn level(self: *const Progress, scene: []const u8) ?*const LevelRecord {
        for (self.records()) |*record| {
            if (std.mem.eql(u8, record.getScene(), scene)) return record;
        }
        return null;
    }

    /// Whether the level whose scene this is has been completed.
    pub fn completed(self: *const Progress, scene: []const u8) bool {
        const record = self.level(scene) orelse return false;
        return record.completed;
    }

    /// **Record a completion**: completed from now on, the time kept when it
    /// is the fastest, the score when it is the highest. Null when the scene
    /// cannot be recorded (an empty or too-long path, or no room left).
    pub fn recordCompletion(self: *Progress, scene: []const u8, seconds: f64, score: ?f64) ?Completion {
        if (scene.len == 0 or scene.len > max_scene_len) return null;
        const record = self.findOrAdd(scene) orelse return null;
        var result = Completion{ .first = !record.completed };
        record.completed = true;
        if (std.math.isFinite(seconds) and seconds >= 0) {
            if (record.best_time == null or seconds < record.best_time.?) {
                record.best_time = seconds;
                result.best_time = true;
            }
        }
        if (score) |value| {
            if (std.math.isFinite(value) and (record.best_score == null or value > record.best_score.?)) {
                record.best_score = value;
                result.best_score = true;
            }
        }
        return result;
    }

    fn findOrAdd(self: *Progress, scene: []const u8) ?*LevelRecord {
        for (self.levels[0..@min(self.level_count, max_levels)]) |*record| {
            if (std.mem.eql(u8, record.getScene(), scene)) return record;
        }
        if (self.level_count >= max_levels) return null;
        const record = &self.levels[self.level_count];
        record.* = .{};
        @memcpy(record.scene[0..scene.len], scene);
        record.scene_len = @intCast(scene.len);
        self.level_count += 1;
        return record;
    }

    /// The player's share of a bus (1 when they never moved it).
    pub fn volume(self: *const Progress, bus: []const u8) f32 {
        for (self.volumeList()) |*entry| {
            if (std.mem.eql(u8, entry.getBus(), bus)) return entry.level;
        }
        return 1;
    }

    /// Whether the player ever set this bus.
    pub fn hasVolume(self: *const Progress, bus: []const u8) bool {
        for (self.volumeList()) |*entry| {
            if (std.mem.eql(u8, entry.getBus(), bus)) return true;
        }
        return false;
    }

    /// Set a bus's share, clamped to 0 … 1. False when the name is empty or
    /// too long, or there is no room for another bus.
    pub fn setVolume(self: *Progress, bus: []const u8, share: f32) bool {
        if (bus.len == 0 or bus.len > max_bus_len) return false;
        const clamped = if (std.math.isFinite(share)) std.math.clamp(share, 0, 1) else 1;
        for (self.volumes[0..@min(self.volume_count, max_volumes)]) |*entry| {
            if (!std.mem.eql(u8, entry.getBus(), bus)) continue;
            entry.level = clamped;
            return true;
        }
        if (self.volume_count >= max_volumes) return false;
        const entry = &self.volumes[self.volume_count];
        entry.* = .{ .level = clamped };
        @memcpy(entry.bus[0..bus.len], bus);
        entry.bus_len = @intCast(bus.len);
        self.volume_count += 1;
        return true;
    }
};

// ─── Writing ───────────────────────────────────────────────────────────────

/// The whole document, pretty-printed with a trailing newline. Caller frees.
/// Deterministic: levels by scene, buses by name.
pub fn write(allocator: std.mem.Allocator, progress: *const Progress) error{OutOfMemory}![]u8 {
    var level_order: [max_levels]u8 = undefined;
    const level_count = progress.records().len;
    for (0..level_count) |index| level_order[index] = @intCast(index);
    std.mem.sort(u8, level_order[0..level_count], progress, levelLess);
    var volume_order: [max_volumes]u8 = undefined;
    const volume_count = progress.volumeList().len;
    for (0..volume_count) |index| volume_order[index] = @intCast(index);
    std.mem.sort(u8, volume_order[0..volume_count], progress, volumeLess);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeDocument(&jws, progress, level_order[0..level_count], volume_order[0..volume_count]) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn levelLess(progress: *const Progress, left: u8, right: u8) bool {
    return std.mem.lessThan(u8, progress.levels[left].getScene(), progress.levels[right].getScene());
}

fn volumeLess(progress: *const Progress, left: u8, right: u8) bool {
    return std.mem.lessThan(u8, progress.volumes[left].getBus(), progress.volumes[right].getBus());
}

fn writeDocument(jws: *Stringify, progress: *const Progress, levels: []const u8, volumes: []const u8) Stringify.Error!void {
    try jws.beginObject();
    try formats.write(jws, .progress);
    try jws.objectField("levels");
    try jws.beginArray();
    for (levels) |index| {
        const record = &progress.levels[index];
        try jws.beginObject();
        try jws.objectField("scene");
        try jws.write(record.getScene());
        try jws.objectField("completed");
        try jws.write(record.completed);
        if (record.best_time) |seconds| {
            try jws.objectField("best_time");
            try jws.write(seconds);
        }
        if (record.best_score) |score| {
            try jws.objectField("best_score");
            try jws.write(score);
        }
        try jws.endObject();
    }
    try jws.endArray();
    try jws.objectField("settings");
    try jws.beginObject();
    try jws.objectField("volume");
    try jws.beginObject();
    for (volumes) |index| {
        const entry = &progress.volumes[index];
        try jws.objectField(entry.getBus());
        try jws.write(entry.level);
    }
    try jws.endObject();
    if (progress.fullscreen) |fullscreen| {
        try jws.objectField("fullscreen");
        try jws.write(fullscreen);
    }
    if (progress.render_scale) |scale| {
        try jws.objectField("render_scale");
        try jws.write(scale);
    }
    if (progress.frame_rate) |rate| {
        try jws.objectField("frame_rate");
        try jws.write(rate);
    }
    if (progress.still) |still| {
        try jws.objectField("still");
        try jws.write(still);
    }
    if (progress.language) |*tag| {
        try jws.objectField("language");
        try jws.write(tag.get());
    }
    try jws.endObject();
    if (!progress.windows.isEmpty()) {
        try jws.objectField("windows");
        try progress.windows.write(jws);
    }
    try jws.endObject();
}

// ─── Reading ───────────────────────────────────────────────────────────────

/// **Read a progress document.** Lenient where a person's hand edit might
/// slip (an unknown key, a record with a path too long, a volume that is not
/// a number: each skipped), strict about what it is: not an object with a
/// `zigame_progress` version is `NotProgress`, a newer version is refused by
/// name rather than half-read.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) Error!Progress {
    if (text.len > max_bytes) return error.NotProgress;
    var parsed = std.json.parseFromSlice(Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotProgress,
    };
    defer parsed.deinit();
    const document = formats.today(parsed.arena.allocator(), .progress, parsed.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => error.NotProgress,
        error.NewerFile => error.UnsupportedVersion,
    };
    const object = switch (document) {
        .object => |object| object,
        else => return error.NotProgress,
    };

    var progress = Progress{};
    if (object.get("levels")) |levels| switch (levels) {
        .array => |array| for (array.items) |item| readLevel(&progress, item),
        else => {},
    };
    if (object.get("settings")) |settings| switch (settings) {
        .object => |fields| {
            if (fields.get("volume")) |volumes| switch (volumes) {
                .object => |map| {
                    var iterator = map.iterator();
                    while (iterator.next()) |entry| {
                        const share = numberOf(entry.value_ptr.*) orelse continue;
                        _ = progress.setVolume(entry.key_ptr.*, @floatCast(share));
                    }
                },
                else => {},
            };
            inline for (.{ "fullscreen", "still" }) |name| if (fields.get(name)) |value| switch (value) {
                .bool => |flag| @field(progress, name) = flag,
                else => {},
            };
            if (fields.get("render_scale")) |value| if (numberOf(value)) |scale| {
                if (scale >= Resolution.least_scale and scale <= Resolution.most_scale) progress.render_scale = @floatCast(scale);
            };
            if (fields.get("frame_rate")) |value| if (numberOf(value)) |rate| {
                if (rate == 0 or (rate >= Resolution.least_rate and rate <= Resolution.most_rate)) progress.frame_rate = @floatCast(rate);
            };
            if (fields.get("language")) |value| if (value == .string) {
                progress.language = Tag.of(value.string);
            };
        },
        else => {},
    };
    if (object.get("windows")) |windows| progress.windows = .read(windows);
    return progress;
}

fn readLevel(progress: *Progress, item: Value) void {
    const fields = switch (item) {
        .object => |object| object,
        else => return,
    };
    const scene = switch (fields.get("scene") orelse return) {
        .string => |text| text,
        else => return,
    };
    if (scene.len == 0 or scene.len > max_scene_len) return;
    const record = progress.findOrAdd(scene) orelse return;
    if (fields.get("completed")) |value| switch (value) {
        .bool => |flag| record.completed = flag,
        else => {},
    };
    if (fields.get("best_time")) |value| {
        if (numberOf(value)) |seconds| {
            if (seconds >= 0) record.best_time = seconds;
        }
    }
    if (fields.get("best_score")) |value| {
        if (numberOf(value)) |score| record.best_score = score;
    }
}

fn numberOf(value: Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(number)) return null;
    // Canonicalise -0.0 to 0.0 so JSON re-encoding is byte-for-byte stable.
    return if (number == 0) 0 else number;
}

/// `m:ss` under an hour, `h:mm:ss` from there — a level's time as a menu
/// shows it. Floored: a run never claims a second it did not take.
pub fn formatTime(buffer: []u8, seconds: f64) []const u8 {
    const whole: u64 = if (std.math.isFinite(seconds) and seconds > 0) std.math.lossyCast(u64, @floor(seconds)) else 0;
    const hours = whole / 3600;
    const minutes = (whole / 60) % 60;
    const secs = whole % 60;
    if (hours > 0) return std.fmt.bufPrint(buffer, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs }) catch buffer[0..0];
    return std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ minutes, secs }) catch buffer[0..0];
}

test {
    _ = @import("progress_tests.zig");
}
