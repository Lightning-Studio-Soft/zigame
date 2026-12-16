//! **The mixer's channel strips**, and where a project says what they are.
//!
//! Five buses exist in every project, because every game has them and a scene
//! that names one should never fail to load:
//!
//! | bus | what goes through it |
//! | --- | --- |
//! | `master` | not a group of its own: a multiplier on all the others, so one slider turns everything down |
//! | `sfx` | one-off world sounds — footsteps, hits, pickups |
//! | `music` | the background track (`Music`'s default) |
//! | `ui` | interface feedback |
//! | `voice` | dialogue |
//!
//! A project may add more, and set the volume any of them starts at:
//!
//! ```json
//! "audio": { "buses": { "music": 0.6, "ambience": 0.8 } }
//! ```
//!
//! `AudioSource.bus` and `Music.bus` are **names**, so adding a bus is a line
//! in `project.json` and nothing else; a name no project declares falls back to
//! `sfx` with one warning, and `zigame check` says so by name. The player's own
//! sliders are `set_bus_volume` at runtime — the manifest sets where they
//! start, not where they stay.
const std = @import("std");
const log = @import("../util/log.zig").scoped(.audio);
const settings = @import("../project/audio_settings.zig");

/// How many buses one project may have, built-ins included. Eight strips is
/// more than any game this engine is for has ever wanted, and it keeps the
/// table an array rather than an allocation.
pub const max_buses: usize = settings.max_buses;
/// Longest bus name.
pub const max_name_len: usize = settings.max_name_bytes;

/// The bus every source falls back to.
pub const default_name = "sfx";
/// The one that is a multiplier rather than a group.
pub const master_name = "master";

/// The buses that exist whatever the project says, in mixer order.
pub const builtin_names = settings.builtin_names;

/// One strip: a name and the volume it starts at.
pub const Bus = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    volume: f32 = 1,

    pub fn getName(self: *const Bus) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Every bus a project has, with its starting volume.
pub const Table = struct {
    entries: [max_buses]Bus = @splat(.{}),
    count: u8 = 0,
    /// The `master` multiplier: not a group, so it is kept apart.
    master: f32 = 1,

    /// The four built-in buses at full volume.
    pub fn init() Table {
        var self = Table{};
        for (builtin_names) |name| _ = self.declare(name);
        return self;
    }

    /// Add a bus (or find it), and answer its index. Null when the table is
    /// full or the name does not fit.
    pub fn declare(self: *Table, name: []const u8) ?u8 {
        if (name.len == 0 or name.len > max_name_len) return null;
        if (self.indexOf(name)) |found| return found;
        if (self.count >= max_buses) return null;
        const index = self.count;
        const entry = &self.entries[index];
        @memcpy(entry.name[0..name.len], name);
        @memset(entry.name[name.len..], 0);
        entry.name_len = @intCast(name.len);
        entry.volume = 1;
        self.count += 1;
        return index;
    }

    /// The index of a named bus, or null. `master` is not one of them.
    pub fn indexOf(self: *const Table, name: []const u8) ?u8 {
        for (0..self.count) |index| {
            if (std.mem.eql(u8, self.entries[index].getName(), name)) return @intCast(index);
        }
        return null;
    }

    /// The index a source naming `name` should use: the declared one, or `sfx`.
    pub fn indexOrDefault(self: *const Table, name: []const u8) u8 {
        if (name.len == 0) return self.indexOf(default_name) orelse 0;
        return self.indexOf(name) orelse self.indexOf(default_name) orelse 0;
    }

    /// Whether the name is one this project answers to (`master` counts).
    pub fn knows(self: *const Table, name: []const u8) bool {
        if (std.mem.eql(u8, name, master_name)) return true;
        return self.indexOf(name) != null;
    }

    /// The buses, in mixer order.
    pub fn all(self: *const Table) []const Bus {
        return self.entries[0..self.count];
    }

    /// Set one bus's volume; `master` sets the multiplier. False when nothing
    /// answers to that name.
    pub fn setVolume(self: *Table, name: []const u8, volume: f32) bool {
        const clamped = @max(0, volume);
        if (std.mem.eql(u8, name, master_name)) {
            self.master = clamped;
            return true;
        }
        const index = self.indexOf(name) orelse return false;
        self.entries[index].volume = clamped;
        return true;
    }

    /// One bus's volume, `master` included.
    pub fn volumeOf(self: *const Table, name: []const u8) ?f32 {
        if (std.mem.eql(u8, name, master_name)) return self.master;
        const index = self.indexOf(name) orelse return null;
        return self.entries[index].volume;
    }

    /// What the mixer should actually set on a group: its own volume times the
    /// master multiplier.
    pub fn mixVolume(self: *const Table, index: u8) f32 {
        if (index >= self.count) return 0;
        return self.entries[index].volume * self.master;
    }
};

/// Create the actual bus order and defaults from a validated manifest candidate.
pub fn fromSettings(value: settings.Settings) settings.Error!Table {
    try value.validate();
    var table = Table.init();
    var entries = value.buses.map.iterator();
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, master_name)) _ = table.declare(entry.key_ptr.*) orelse return error.InvalidAudioSettings;
        if (!table.setVolume(entry.key_ptr.*, entry.value_ptr.*)) return error.InvalidAudioSettings;
    }
    return table;
}

/// Serialize resolved starting gains, including implicit built-in buses.
pub fn settingsJson(allocator: std.mem.Allocator, value: settings.Settings) ![]u8 {
    var table = try fromSettings(value);
    var values: std.json.ObjectMap = .empty;
    defer values.deinit(allocator);
    try values.put(allocator, "master", .{ .float = table.master });
    for (table.all()) |*entry| try values.put(allocator, entry.getName(), .{ .float = entry.volume });
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(allocator);
    try object.put(allocator, "buses", .{ .object = values });
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try std.json.Stringify.value(std.json.Value{ .object = object }, .{ .whitespace = .indent_2 }, &writer.writer);
    return writer.toOwnedSlice();
}

/// The `audio` key of a manifest, as far as this file cares.
const AudioKey = struct {
    audio: ?struct {
        buses: ?std.json.ArrayHashMap(f32) = null,
    } = null,
};

/// Low-level reader supporting minimal backend fixtures. Normal project opening
/// validates the typed audio settings first; here malformed input uses defaults.
pub fn fromManifest(allocator: std.mem.Allocator, json: []const u8) Table {
    var table = Table.init();
    const parsed = std.json.parseFromSlice(AudioKey, allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return table;
    defer parsed.deinit();
    const audio = parsed.value.audio orelse return table;
    const buses = audio.buses orelse return table;

    // Declared in the manifest's own order, so `all()` reads the way the file
    // does and a settings sheet lists them the way the author wrote them.
    var iter = buses.map.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        const volume = entry.value_ptr.*;
        if (!std.math.isFinite(volume) or volume < 0) {
            log.warn("project.json: audio bus \"{s}\" needs a volume of 0 or more", .{name});
            continue;
        }
        if (std.mem.eql(u8, name, master_name)) {
            table.master = volume;
            continue;
        }
        const index = table.declare(name) orelse {
            log.warn("project.json: at most {d} audio buses; \"{s}\" is ignored", .{ max_buses, name });
            continue;
        };
        table.entries[index].volume = volume;
    }
    return table;
}

test "a project with no audio key has the four built-in buses at full volume" {
    const table = fromManifest(std.testing.allocator, "{\"name\":\"Game\"}");
    try std.testing.expectEqual(@as(u8, 4), table.count);
    try std.testing.expect(table.indexOf("sfx") != null);
    try std.testing.expect(table.indexOf("music") != null);
    try std.testing.expectEqual(@as(?f32, 1), table.volumeOf("sfx"));
    try std.testing.expectEqual(@as(?f32, 1), table.volumeOf("master"));
    try std.testing.expect(table.indexOf("ambience") == null);
}

test "the manifest sets starting volumes and adds buses of its own" {
    const table = fromManifest(std.testing.allocator,
        \\{"audio":{"buses":{"music":0.5,"ambience":0.25,"master":0.8}}}
    );
    try std.testing.expectEqual(@as(?f32, 0.5), table.volumeOf("music"));
    try std.testing.expectEqual(@as(?f32, 0.25), table.volumeOf("ambience"));
    try std.testing.expectEqual(@as(f32, 0.8), table.master);
    // ...and the built-ins are still there.
    try std.testing.expectEqual(@as(?f32, 1), table.volumeOf("sfx"));
    try std.testing.expect(table.knows("ambience"));
    try std.testing.expect(!table.knows("nope"));
}

test "master multiplies every strip, and an unknown name lands on sfx" {
    var table = Table.init();
    try std.testing.expect(table.setVolume("music", 0.5));
    try std.testing.expect(table.setVolume("master", 0.5));
    try std.testing.expect(!table.setVolume("nope", 1));
    const music = table.indexOf("music").?;
    try std.testing.expectEqual(@as(f32, 0.25), table.mixVolume(music));
    try std.testing.expectEqual(table.indexOf("sfx").?, table.indexOrDefault("nope"));
    try std.testing.expectEqual(table.indexOf("sfx").?, table.indexOrDefault(""));
}

test "a malformed audio table is the built-in one and never a failure" {
    try std.testing.expectEqual(@as(u8, 4), fromManifest(std.testing.allocator, "not json").count);
    try std.testing.expectEqual(@as(u8, 4), fromManifest(std.testing.allocator, "{\"audio\":7}").count);
    const negative = fromManifest(std.testing.allocator, "{\"audio\":{\"buses\":{\"music\":-1}}}");
    try std.testing.expectEqual(@as(?f32, 1), negative.volumeOf("music"));
}
