//! **What a copy of a game says of itself to another one** (docs/NETWORKING.md
//! -> "Two versions that meet"): a joiner in its `hello`, a host in its
//! `welcome` and when it turns a joiner away. From the two, each side says in
//! words a player reads which copy is the older one and who has to update.
//!
//! It stands at the end of those messages, past what a zigame that knows
//! nothing of it reads (1.0.0):
//!
//! ```
//! engine   u8 length, bytes   the zigame it runs on: `1.1.0`
//! version  u8 length, bytes   the game's own version; empty when it has none
//! name     u8 length, bytes   the game's name; empty in a refusal
//! ```
//!
//! ⚠ Every later version keeps this part where it is and adds after it: two
//! that cannot play together still have to tell each other why.
//!
//! **A stranger sent it.** A length past what is left ends the reading, a
//! version is one by the rule for a project's own or it is none, and only its
//! numbers are ever shown (`Theirs`). The name is compared, never shown.
const std = @import("std");
const span = @import("../util/span.zig");
const isNewer = @import("../package/update.zig").isNewer;
const validVersion = @import("../project/metadata_settings.zig").validVersion;
const this_engine = @import("../version.zig").engine;
const Manifest = @import("../project/manifest.zig").Manifest;

/// The longest of the three texts; a longer one is cut.
pub const max_text = 48;
/// The most `write` writes.
pub const max_len = 3 * (1 + max_text);

/// One of the three texts.
pub const Text = struct {
    bytes: [max_text]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(text: []const u8) Text {
        var self: Text = .{ .len = @intCast(@min(text.len, max_text)) };
        @memcpy(self.bytes[0..self.len], text[0..self.len]);
        return self;
    }

    pub fn get(self: *const Text) []const u8 {
        return self.bytes[0..@min(self.len, max_text)];
    }
};

/// What one side says. With no `engine` it says nothing, and nothing is sent.
pub const About = struct {
    /// The zigame it runs on.
    engine: Text = .{},
    /// The game's own version (`project.json` -> `version`).
    version: Text = .{},
    /// The game's name.
    name: Text = .{},

    /// What this program says of the project behind `manifest`. A version the
    /// other side would not believe is left out here too, so that both sides
    /// compare the same.
    pub fn of(manifest: *const Manifest) About {
        var self: About = .{ .engine = .of(this_engine), .version = .of(manifest.version orelse ""), .name = .of(manifest.name) };
        if (!isVersion(self.version.get())) self.version = .{};
        return self;
    }

    /// The same without the name, which a refusal leaves out: the side that
    /// refuses has compared it already.
    pub fn nameless(self: About) About {
        return .{ .engine = self.engine, .version = self.version };
    }

    /// The bytes that say it, in `out`; none for one that says nothing.
    pub fn write(self: *const About, out: *[max_len]u8) []const u8 {
        if (self.engine.len == 0) return out[0..0];
        var used: usize = 0;
        for ([_]*const Text{ &self.engine, &self.version, &self.name }) |text| {
            const bytes = text.get();
            out[used] = @intCast(bytes.len);
            @memcpy(out[used + 1 ..][0..bytes.len], bytes);
            used += 1 + bytes.len;
        }
        return out[0..used];
    }

    /// What the end of a message says; null when it says nothing (a zigame
    /// before this part wrote it) or something else.
    pub fn read(bytes: []const u8) ?About {
        var self: About = .{};
        var at: usize = 0;
        for ([_]*Text{ &self.engine, &self.version, &self.name }) |text| {
            if (!span.fits(usize, at, 1, bytes.len)) return null;
            const length: usize = bytes[at];
            if (length > max_text or !span.fits(usize, at + 1, length, bytes.len)) return null;
            text.* = .of(bytes[at + 1 ..][0..length]);
            at += 1 + length;
        }
        if (!isVersion(self.engine.get())) return null;
        if (!isVersion(self.version.get())) self.version = .{};
        return self;
    }

    /// Whether the two name different games. A copy that says no name leaves
    /// it open.
    pub fn namesAnother(self: *const About, other: *const About) bool {
        return self.name.len != 0 and other.name.len != 0 and !std.mem.eql(u8, self.name.get(), other.name.get());
    }
};

fn isVersion(text: []const u8) bool {
    return text.len > 0 and validVersion(text);
}

/// **The other side's version, as it is shown**: its numbers. What stands
/// after them can be made to read as a web address; that it is a pre-release
/// is said in this side's words.
pub const Theirs = struct {
    said: []const u8,

    /// `1.2.0`, or `1.2.0 pre-release`.
    pub fn format(self: Theirs, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const end = std.mem.indexOfAny(u8, self.said, "-+") orelse self.said.len;
        try writer.writeAll(self.said[0..end]);
        if (std.mem.startsWith(u8, self.said[end..], "-")) try writer.writeAll(" pre-release");
    }
};

/// How two copies of one game compare.
pub const Age = union(enum) {
    mine_older: Versions,
    theirs_older: Versions,
    /// They are of the same versions, and still not the same.
    same,
};

/// The two versions that tell which copy is the older one.
pub const Versions = struct {
    mine: []const u8,
    theirs: Theirs,
    /// Whose they are: the game's own, or the zigame each runs on.
    of: enum { game, engine },
};

/// **Which copy is the older one**: by the game's own version where both have
/// one, in the order the updater puts them (`update.isNewer`), then by the
/// zigame each runs on. Borrows from both.
pub fn compare(mine: *const About, theirs: *const About) Age {
    if (mine.version.len > 0 and theirs.version.len > 0) {
        if (order(.{ .mine = mine.version.get(), .theirs = .{ .said = theirs.version.get() }, .of = .game })) |age| return age;
    }
    return order(.{ .mine = mine.engine.get(), .theirs = .{ .said = theirs.engine.get() }, .of = .engine }) orelse .same;
}

fn order(versions: Versions) ?Age {
    if (isNewer(versions.theirs.said, versions.mine)) return .{ .mine_older = versions };
    if (isNewer(versions.mine, versions.theirs.said)) return .{ .theirs_older = versions };
    return null;
}

/// The other side of a join that did not come about.
pub const Other = struct {
    /// What it said of itself; null for a zigame before this part, which is
    /// an older one unless it is said to be `newer`.
    about: ?*const About,
    newer: bool = false,
    /// Both said a name, and not the same one: another game, or a copy of
    /// this one that somebody named differently.
    other_game: bool = false,

    /// Which of the sentences below it gets, whatever versions are in it.
    pub fn answer(self: Other, mine: *const About) u8 {
        const age: std.meta.Tag(Age) = if (self.about) |said| compare(mine, said) else if (self.newer) .mine_older else .theirs_older;
        return @as(u8, @backingInt(age)) * 2 + @intFromBool(self.other_game);
    }
};

/// Room for the longest of the sentences below, with two versions of
/// `max_text` in it.
pub const max_words = 224;

/// **What a joiner reads** when the host has another version of the game.
pub fn joinerWords(buffer: *[max_words]u8, mine: *const About, host: Other) []const u8 {
    const said = host.about orelse return if (host.newer)
        "update the game: the host has a newer version"
    else
        "the host has an older version of the game: ask them to update it";
    var room: [max_versions]u8 = undefined;
    return switch (compare(mine, said)) {
        .mine_older => |versions| if (host.other_game)
            print(buffer, "the host plays another game, or a newer version of this one ({s})", .{both(&room, versions)})
        else
            print(buffer, "update the game: the host has a newer version ({s})", .{both(&room, versions)}),
        .theirs_older => |versions| if (host.other_game)
            print(buffer, "the host plays another game, or an older version of this one ({s})", .{both(&room, versions)})
        else
            print(buffer, "the host has an older version of the game ({s}): ask them to update it", .{both(&room, versions)}),
        .same => if (host.other_game) "the host plays another game" else "the host's copy of the game is not the same as this one: update the game on both sides",
    };
}

/// **What a host reads** when it turned a joiner away for having another
/// version of the game.
pub fn hostWords(buffer: *[max_words]u8, mine: *const About, joiner: Other) []const u8 {
    const said = joiner.about orelse return if (joiner.newer)
        "update the game: a player with a newer version could not join"
    else
        "a player with an older version of the game could not join: ask them to update it";
    var room: [max_versions]u8 = undefined;
    return switch (compare(mine, said)) {
        .mine_older => |versions| if (joiner.other_game)
            print(buffer, "a player of another game, or of a newer version of this one ({s}), could not join", .{both(&room, versions)})
        else
            print(buffer, "update the game: a player with a newer version ({s}) could not join", .{both(&room, versions)}),
        .theirs_older => |versions| if (joiner.other_game)
            print(buffer, "a player of another game, or of an older version of this one ({s}), could not join", .{both(&room, versions)})
        else
            print(buffer, "a player with an older version of the game ({s}) could not join: ask them to update it", .{both(&room, versions)}),
        .same => if (joiner.other_game) "a player of another game could not join" else "a player whose copy of the game is not the same as this one could not join: update the game on both sides",
    };
}

/// **Why two that play together may drift apart**: they are copies of the same
/// project on two zigames. Null when both run the same one, or the other side
/// said nothing of itself.
pub fn enginesDiffer(mine: *const About, theirs: ?*const About) ?Versions {
    const said = theirs orelse return null;
    if (mine.engine.len == 0 or std.mem.eql(u8, mine.engine.get(), said.engine.get())) return null;
    return .{ .mine = mine.engine.get(), .theirs = .{ .said = said.engine.get() }, .of = .engine };
}

const max_versions = 2 * max_text + 48;

/// `1.2.0; this is 1.1.0`, or `made with zigame 1.2.0; this one with 1.1.0`.
fn both(room: *[max_versions]u8, versions: Versions) []const u8 {
    return switch (versions.of) {
        .game => std.fmt.bufPrint(room, "{f}; this is {s}", .{ versions.theirs, versions.mine }),
        .engine => std.fmt.bufPrint(room, "made with zigame {f}; this one with {s}", .{ versions.theirs, versions.mine }),
    } catch "not the version this one is";
}

fn print(buffer: *[max_words]u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buffer, format, args) catch "the two copies of the game are not the same version: update the game on both sides";
}

test {
    _ = @import("about_tests.zig");
}
