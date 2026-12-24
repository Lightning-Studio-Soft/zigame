//! **An offer at the right moment, once**: what zigame could do for the person
//! about the very thing they are doing, which they may not know of. One quiet
//! line over the composer says it (`tip_line.zig`), with **Show me** and a cross.
//!
//! The offers are rows of data (`all`) and `choose` is the whole rule: what just
//! happened, what was offered before (here or by the agent), what is connected.
//! A new one is a row, and `tips_tests.zig` holds every row: its feature is in
//! the list, its words fit the line, and a paid service says that it costs.
//!
//! Each comes once in a person's life with zigame (`State.seen`, in
//! `editor.json`), one in a session at most, never while a turn runs, and none
//! with the switch off (Settings → Appearance).
const std = @import("std");
const features = @import("../project/features.zig");
const feature_needs = @import("feature_needs.zig");
const engine_release = @import("../package/engine_release.zig");

/// What just happened.
pub const Moment = enum {
    /// Somebody asks the agent for a 3D model (`tip_words.zig`).
    model_asked,
    /// A turn that made a model in Blender was taken back.
    model_undone,
    /// A turn took long (`long_turn_ms`).
    long_turn,
    /// The game's play tests ran and passed.
    tests_passed,
    /// Ten steps are kept (`many_checkpoints`).
    ten_checkpoints,
    /// The game was built for other computers.
    built,
};

pub const Moments = std.EnumSet(Moment);

/// A turn this long is one that several agents could have shared.
pub const long_turn_ms: u64 = 3 * 60 * 1000;
/// So many steps are worth going back to.
pub const many_checkpoints: usize = 10;

pub const Tip = struct {
    /// The feature it is about (`features.find`), which Show me shows where it
    /// is; also the name `State.seen` keeps.
    feature: []const u8,
    /// Any of these makes it due.
    on: []const Moment,
    /// The line. Short: it stands beside two buttons in the narrow chat.
    text: []const u8,
    /// Said only to somebody who has not got this yet.
    lacks: ?features.Need = null,
    /// Said only to somebody who has this.
    with: ?features.Need = null,
};

/// **The offers**, the first due one wins. At most `max_tips`.
pub const all = [_]Tip{
    .{ .feature = "tripo", .on = &.{ .model_asked, .model_undone }, .lacks = .tripo, .text = "Tripo can make a 3D model from a picture, on your own account, which costs credits." },
    .{ .feature = "lanes", .on = &.{.long_turn}, .with = .claude_code, .text = "Several agents can work at once, each on its own copy of the game." },
    .{ .feature = "record", .on = &.{.tests_passed}, .text = "zigame can make a video of you playing, with the game's sound." },
    .{ .feature = "history", .on = &.{.ten_checkpoints}, .text = "Every step is kept with a picture, and you can go back to any of them." },
    .{ .feature = "itch", .on = &.{.built}, .lacks = .itch, .text = "zigame can put this game on itch.io for you." },
    .{ .feature = "signing", .on = &.{.built}, .lacks = .certificate, .text = "A game nobody signed gets a warning; a certificate, paid by the year, puts your name on it." },
};

/// More would be an advertisement.
pub const max_tips = 8;

/// The name of a tip as `editor.json` keeps it.
const Name = engine_release.Text(32);

/// **The tips a person had**, by name. One that a newer zigame added is kept too,
/// so that going back a version and forth again repeats nothing.
pub const Seen = struct {
    names: [capacity]Name = @splat(.{}),
    count: u8 = 0,

    const capacity = 32;

    pub fn has(self: *const Seen, name: []const u8) bool {
        for (self.names[0..self.count]) |*seen| {
            if (std.mem.eql(u8, seen.slice(), name)) return true;
        }
        return false;
    }

    /// Keep `name`. A full list says no to nothing: it forgets its oldest.
    pub fn add(self: *Seen, name: []const u8) void {
        const kept: Name = .of(name);
        if (kept.len == 0 or self.has(name)) return;
        if (self.count == capacity) {
            std.mem.copyForwards(Name, self.names[0 .. capacity - 1], self.names[1..]);
            self.count -= 1;
        }
        self.names[self.count] = kept;
        self.count += 1;
    }

    /// Take `name` out again.
    pub fn remove(self: *Seen, name: []const u8) void {
        for (self.names[0..self.count], 0..) |*seen, index| {
            if (!std.mem.eql(u8, seen.slice(), name)) continue;
            std.mem.copyForwards(Name, self.names[index .. self.count - 1], self.names[index + 1 .. self.count]);
            self.count -= 1;
            self.names[self.count] = .{};
            return;
        }
    }

    /// Keep everything `other` holds.
    pub fn addAll(self: *Seen, other: *const Seen) void {
        for (other.names[0..other.count]) |*name| self.add(name.slice());
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Seen {
        return of(try std.json.innerParse([]const []const u8, allocator, source, options));
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Seen {
        return of(try std.json.innerParseFromValue([]const []const u8, allocator, source, options));
    }

    pub fn jsonStringify(self: Seen, stringify: anytype) !void {
        try stringify.beginArray();
        for (self.names[0..self.count]) |*name| try stringify.write(name.slice());
        try stringify.endArray();
    }

    fn of(names: []const []const u8) Seen {
        var self: Seen = .{};
        for (names) |name| self.add(name);
        return self;
    }
};

/// What `editor.json` keeps under `tips`.
pub const State = struct {
    /// Settings → Appearance → Tips.
    on: bool = true,
    seen: Seen = .{},
};

/// **The tip that is due**, or null. It is the caller who keeps that it was had.
pub fn choose(happened: Moments, state: *const State, known: *const feature_needs.Known) ?*const Tip {
    if (!state.on) return null;
    for (&all) |*tip| {
        if (!state.seen.has(tip.feature) and isDue(tip, happened) and isNews(tip, known)) return tip;
    }
    return null;
}

/// Whether `tip` offers what somebody with `known` neither has nor was asked
/// about.
pub fn isNews(tip: *const Tip, known: *const feature_needs.Known) bool {
    const feature = features.find(tip.feature) orelse return false;
    // Connected already, or nobody could look: there is nothing to offer.
    if (tip.lacks) |need| if (known.of(need) != .missing) return false;
    if (tip.with) |need| if (known.of(need) != .there) return false;
    if (tip.lacks == null and !known.enough(feature)) return false;
    // The agent asked about it in this project, and the person answered.
    return !known.askedAbout(feature);
}

fn isDue(tip: *const Tip, happened: Moments) bool {
    for (tip.on) |moment| {
        if (happened.contains(moment)) return true;
    }
    return false;
}

test {
    _ = @import("tips_tests.zig");
}
