//! **A cue** (docs/NETWORKING.md → "Cues"): what a moment looks and sounds
//! like — a hit, a heal, a door that slams. It is seen and heard and changes
//! nothing, so a match sends which one, where and its seed, and never its
//! parts. `cues/<name>.cue.json` says what it is made of:
//!
//! ```json
//! {
//!   "effect": "prefabs/sparks.json", "life": 1.5,
//!   "sound": "assets/hit.wav", "volume": 0.8, "pitch_spread": 0.1,
//!   "animation": "Flinch", "layer": "Upper"
//! }
//! ```
//!
//! Its effect is a prefab, or an effect by its name (docs/EFFECTS.md):
//! `"effect": "explosion"`.
//!
//! A sound, a prefab or an effect file can be named in a cue's place, for one
//! that is only that.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const asset_path = @import("../assets/asset_path.zig");
const effect_library = @import("../effects/library.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.cues);

const Allocator = std.mem.Allocator;
const FieldDescriptor = component_meta.FieldDescriptor;

/// Where cue files live, and what their names end in.
pub const folder = "cues";
pub const extension = ".cue.json";
/// Longest name `play` takes: a cue's, or a sound's or a prefab's path.
pub const max_name_len: usize = 95;
/// Largest cue file read.
pub const max_bytes: usize = 16 * 1024;
/// The most entities a cue's effect may be made of.
pub const max_effect_parts: usize = 64;
/// Longest path in a cue, and longest name of a clip, a layer or a bus.
const max_path_len: usize = 127;
const max_word_len: usize = 63;

pub const Cue = struct {
    /// An effect by its name, or a prefab put at the place for its look alone:
    /// no body, no script and no rule of it works (`lookOf`). Empty: nothing.
    effect: [max_path_len + 1]u8 = @splat(0),
    effect_len: u8 = 0,
    /// Seconds the effect stays; an effect by its name that ends by itself
    /// always plays to its end.
    life: f32 = 2,
    /// The effect rides on the entity the cue is about.
    follow: bool = false,
    /// A sound file. Empty: none.
    sound: [max_path_len + 1]u8 = @splat(0),
    sound_len: u8 = 0,
    volume: f32 = 1,
    pitch: f32 = 1,
    /// Up to this much higher or lower each time.
    pitch_spread: f32 = 0,
    /// The mixer bus; empty is `sfx`.
    bus: [max_word_len + 1]u8 = @splat(0),
    bus_len: u8 = 0,
    /// Mixed flat instead of heard from the place.
    flat: bool = false,
    /// A clip the entity plays once, on `layer`.
    animation: [max_word_len + 1]u8 = @splat(0),
    animation_len: u8 = 0,
    /// The `AnimationLayers` row it plays on.
    layer: [max_word_len + 1]u8 = @splat(0),
    layer_len: u8 = 0,
    /// A trigger of the entity's `AnimationStates` machine to fire.
    trigger: [max_word_len + 1]u8 = @splat(0),
    trigger_len: u8 = 0,
    /// How far from a player's own character it is sent to them, metres; 0 is
    /// everyone who has the entity it is about, or everyone.
    range: f32 = 0,

    pub fn getEffect(self: *const Cue) []const u8 {
        return self.effect[0..self.effect_len];
    }

    pub fn getSound(self: *const Cue) []const u8 {
        return self.sound[0..self.sound_len];
    }

    pub fn getBus(self: *const Cue) []const u8 {
        return self.bus[0..self.bus_len];
    }

    pub fn getAnimation(self: *const Cue) []const u8 {
        return self.animation[0..self.animation_len];
    }

    pub fn getLayer(self: *const Cue) []const u8 {
        return self.layer[0..self.layer_len];
    }

    pub fn getTrigger(self: *const Cue) []const u8 {
        return self.trigger[0..self.trigger_len];
    }

    /// Nothing to see and nothing to hear.
    pub fn isEmpty(self: *const Cue) bool {
        return self.effect_len == 0 and self.sound_len == 0 and self.animation_len == 0 and self.trigger_len == 0;
    }
};

const fields = [_]FieldDescriptor{
    .{ .name = "effect", .display_name = "Effect", .field_type = .string, .len_field = "effect_len", .tooltip = "An effect by its name (explosion), or a prefab put at the place for its look alone (prefabs/sparks.json)." },
    .{ .name = "life", .display_name = "Life", .field_type = .float, .min = 0.05, .max = 600, .speed = 0.1, .tooltip = "Seconds the effect stays. One that ends by itself plays to its end." },
    .{ .name = "follow", .display_name = "Follow", .field_type = .bool, .tooltip = "The effect rides on the entity the cue is about." },
    .{ .name = "sound", .display_name = "Sound", .field_type = .string, .len_field = "sound_len", .tooltip = "A sound file: assets/hit.wav." },
    .{ .name = "volume", .display_name = "Volume", .field_type = .float, .min = 0, .max = 4, .speed = 0.01, .tooltip = "1 is the file as recorded." },
    .{ .name = "pitch", .display_name = "Pitch", .field_type = .float, .min = 0.1, .max = 8, .speed = 0.01, .tooltip = "2 is an octave up." },
    .{ .name = "pitch_spread", .display_name = "Pitch spread", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "Up to this much higher or lower each time." },
    .{ .name = "bus", .display_name = "Bus", .field_type = .string, .len_field = "bus_len", .tooltip = "The mixer bus; empty is sfx." },
    .{ .name = "flat", .display_name = "Flat", .field_type = .bool, .tooltip = "Mixed flat instead of heard from the place." },
    .{ .name = "animation", .display_name = "Animation", .field_type = .string, .len_field = "animation_len", .tooltip = "A clip the entity plays once, on the layer below." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .tooltip = "The AnimationLayers row the clip plays on." },
    .{ .name = "trigger", .display_name = "Trigger", .field_type = .string, .len_field = "trigger_len", .tooltip = "A trigger of the entity's AnimationStates machine to fire." },
    .{ .name = "range", .display_name = "Range", .field_type = .float, .min = 0, .max = 100000, .speed = 1, .tooltip = "How far from a player it is sent to them, metres; 0 is everyone who has the entity." },
};

/// The file's description: what the field walker reads and writes it with.
pub const meta = component_meta.describe(Cue, .{
    .name = "Cue",
    .category = "Effects",
    .description = "A cue file: an effect, a sound and an animation played together.",
}, &fields);

pub const ParseError = error{
    /// Not JSON, or not a JSON object.
    InvalidJson,
    /// A key or value is not one a cue has; the `Diag` says which.
    InvalidField,
    OutOfMemory,
};

fn say(diag: *serialization.Diag, comptime fmt: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(&diag.buffer);
    writer.print(fmt, args) catch {};
    diag.len = writer.buffered().len;
}

/// Read a cue file's text into `out`.
pub fn parse(allocator: Allocator, json: []const u8, out: *Cue, diag: *serialization.Diag) ParseError!void {
    diag.* = .{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            say(diag, "not valid JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        say(diag, "a cue is a JSON object: {{ \"effect\": …, \"sound\": … }}", .{});
        return error.InvalidJson;
    }
    out.* = .{};
    serialization.applyComponentJsonDiag(&meta, @ptrCast(out), parsed.value, diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidField,
    };
}

/// A cue as its file. Caller frees.
pub fn encode(allocator: Allocator, cue: *const Cue) error{OutOfMemory}![]u8 {
    var copy = cue.*;
    return serialization.componentToJson(allocator, &meta, @ptrCast(&copy));
}

/// What a name means.
pub const Kind = enum {
    /// A file under `cues/`, by its name or its path.
    file,
    sound,
    /// A prefab, or an effect file.
    prefab,
};

pub fn kindOf(name: []const u8) Kind {
    if (std.mem.endsWith(u8, name, extension)) return .file;
    if (std.ascii.endsWithIgnoreCase(name, ".wav") or std.ascii.endsWithIgnoreCase(name, ".ogg")) return .sound;
    if (std.mem.endsWith(u8, name, ".json")) return .prefab;
    return .file;
}

/// What a cue's `effect` names.
pub const Look = enum {
    /// A prefab of the project's, or of one of its packages.
    prefab,
    /// An effect: `explosion`, `boss/slam`, `effects/slam.effect.json`.
    effect,
    /// Nothing a cue can show.
    neither,
};

pub fn lookOf(name: []const u8) Look {
    if (isPrefab(name)) return .prefab;
    if (name.len == 0 or name.len > max_name_len or std.mem.indexOf(u8, name, "..") != null or name[0] == '/') return .neither;
    if (std.mem.endsWith(u8, name, effect_library.extension)) return .effect;
    // Anything else with a dot in it is a file of another kind.
    return if (std.mem.indexOfAny(u8, name, ".\\:") == null) .effect else .neither;
}

fn isPrefab(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".json") or std.mem.indexOf(u8, path, "..") != null) return false;
    if (std.mem.startsWith(u8, path, "prefabs/")) return true;
    if (!std.mem.startsWith(u8, path, "packages/")) return false;
    const inside = std.mem.indexOfScalarPos(u8, path, "packages/".len, '/') orelse return false;
    return std.mem.startsWith(u8, path[inside + 1 ..], "prefabs/");
}

/// Room for the path a cue's name means.
pub const PathBuffer = [max_name_len + folder.len + extension.len + 1]u8;

/// The file a cue's name means: `hit` is `cues/hit.cue.json`.
pub fn pathOf(buffer: *PathBuffer, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > max_name_len) return null;
    if (std.mem.endsWith(u8, name, extension)) return name;
    return std.fmt.bufPrint(buffer, folder ++ "/{s}" ++ extension, .{name}) catch null;
}

// ─── The cues of a session ──────────────────────────────────────────────────

/// The cues a session has played, by name, each read once and kept until its
/// file changes. One that will not read is warned about once.
pub const Cache = struct {
    entries: std.StringHashMapUnmanaged(?*Cue) = .empty,

    pub fn deinit(self: *Cache, allocator: Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
    }

    /// Forget them all: a file changed.
    pub fn clear(self: *Cache, allocator: Allocator) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |cue| allocator.destroy(cue);
        }
        self.entries.clearRetainingCapacity();
    }

    /// What `name` is made of; null when it is nothing that can be read.
    pub fn get(self: *Cache, allocator: Allocator, root: []const u8, name: []const u8) ?*const Cue {
        if (self.entries.get(name)) |known| return known;
        const cue = load(allocator, root, name);
        const key = allocator.dupe(u8, name) catch {
            if (cue) |made| allocator.destroy(made);
            return null;
        };
        self.entries.put(allocator, key, cue) catch {
            allocator.free(key);
            if (cue) |made| allocator.destroy(made);
            return null;
        };
        return cue;
    }
};

fn load(allocator: Allocator, root: []const u8, name: []const u8) ?*Cue {
    if (name.len == 0 or name.len > max_name_len) {
        log.warn("a cue's name is 1 to {d} bytes; \"{s}\" is {d}", .{ max_name_len, name[0..@min(name.len, 48)], name.len });
        return null;
    }
    const cue = allocator.create(Cue) catch return null;
    cue.* = .{};
    switch (kindOf(name)) {
        .sound => {
            @memcpy(cue.sound[0..name.len], name);
            cue.sound_len = @intCast(name.len);
            return cue;
        },
        .prefab => {
            @memcpy(cue.effect[0..name.len], name);
            cue.effect_len = @intCast(name.len);
            return cue;
        },
        .file => {},
    }
    var buffer: PathBuffer = undefined;
    const path = pathOf(&buffer, name).?;
    readInto(allocator, root, path, cue) catch |err| {
        if (err != error.NoProject and err != error.InvalidJson and err != error.InvalidField) log.warn("cue \"{s}\": {s} not read ({s})", .{ name, path, @errorName(err) });
        allocator.destroy(cue);
        return null;
    };
    return cue;
}

fn readInto(allocator: Allocator, root: []const u8, path: []const u8, cue: *Cue) !void {
    if (root.len == 0) return error.NoProject;
    const absolute = (try asset_path.joinUnder(allocator, root, path)) orelse return error.OutsideProject;
    defer allocator.free(absolute);
    const text = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), absolute, allocator, .limited(max_bytes));
    defer allocator.free(text);
    var diag: serialization.Diag = .{};
    parse(allocator, text, cue, &diag) catch |err| {
        if (err != error.OutOfMemory) log.warn("{s}: {s}", .{ path, diag.message() });
        return err;
    };
}

test {
    _ = @import("cue_file_tests.zig");
}
