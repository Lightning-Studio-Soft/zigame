//! **The version a command came with** (docs/PROJECT_FORMAT.md → "The engine
//! version"). A command on an older project is that version's to run, and one it
//! doesn't have it answers with "unknown command" and its whole help: whoever
//! typed it thinks their own zigame lacks what they read about. `lackedBy` finds
//! that out before the command is passed on (`engine_handover.zig`).
//!
//! A new command needs a row here, and so does a new flag of an old one: the
//! tests hold the table against each release's frozen surface
//! (`src/surface/releases.zig`). Where a pre-release of its version is out
//! already, the row says the last one without it.
const std = @import("std");
const args = @import("args.zig");
const old_commands = @import("old_commands.zig");

pub const New = struct {
    /// The command's words without its placeholders. What comes after them came
    /// with them: `player` is `player set` too.
    command: []const u8,
    /// The command is older, and only this flag of it is new.
    flag: ?[]const u8 = null,
    /// The command is older, and only what it does with a folder and no more
    /// words is new. The flags it takes then came with that.
    alone: bool = false,
    since: []const u8,
    /// The last pre-release of `since` that did not have it yet; null where the
    /// first of them did. A project may be on one, and it can be fetched.
    not_yet_in: ?[]const u8 = null,

    /// Whether zigame `engine` is from before this. A pre-release of `since`
    /// after `not_yet_in` may have it already, so it is not.
    pub fn isLackedBy(self: New, engine: []const u8) bool {
        var older = std.SemanticVersion.parse(engine) catch return false;
        if (self.not_yet_in) |last| {
            const without = std.SemanticVersion.parse(last) catch return false;
            if (older.order(without) != .gt) return true;
        }
        older.pre = null;
        const since = std.SemanticVersion.parse(self.since) catch return false;
        return older.order(since) == .lt;
    }

    /// `player`, `capture --progress` or `perf <dir>`.
    pub fn format(self: New, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.command);
        if (self.alone) try writer.writeAll(" <dir>");
        if (self.flag) |flag| try writer.print(" {s}", .{flag});
    }
};

pub const table = [_]New{
    .{ .command = "agent-setup", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "animation", .since = "1.1.0" },
    .{ .command = "aside delete", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "asset borrow", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "asset render", .flag = "--body", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "asset render", .flag = "--clip", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "behaviour", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "blender stage", .flag = "--spawn", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "body", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "capture", .flag = "--progress", .since = "1.1.0", .not_yet_in = "1.1.0-rc.2" },
    .{ .command = "check", .flag = "--no-pictures", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "checkpoint", .since = "1.1.0", .not_yet_in = "1.1.0-rc.2" },
    .{ .command = "colorblind", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "copies", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "docs effects", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "docs features", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "doctor", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "effect", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "engine", .since = "1.1.0" },
    .{ .command = "features", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input context", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input controls", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input drop_in", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input lights", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input lost_controller", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "input rumble", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "limbs", .since = "1.1.0" },
    .{ .command = "check-creature", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "nav", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "net simulate", .flag = "--shots", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "net told", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    // 1.0.0 had `perf <dir> ls` and `perf <dir> set`.
    .{ .command = "perf", .alone = true, .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "play-look", .since = "1.1.0", .not_yet_in = "1.1.0-rc.2" },
    .{ .command = "player", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "ragdolls", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "remove-file", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "rumble", .flag = "--left", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "rumble", .flag = "--right", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "rumble", .flag = "--strength", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "run", .flag = "--language", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "runtimes bundle", .flag = "--signed", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "saves", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "scene bones", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "scene edit", .since = "1.1.0" },
    .{ .command = "scene read", .since = "1.1.0" },
    .{ .command = "scene shapes", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "scene unpack", .since = "1.1.0" },
    .{ .command = "screen check", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "screen layout", .flag = "--detail", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "screen layout", .flag = "--language", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "screenshot", .flag = "--path-traced", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "screenshot", .flag = "--view", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "start-history", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "strings ls", .flag = "--language", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "strings rm", .flag = "--language", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "subtitles", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "test", .flag = "--no-new-golden", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "timeline", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "ui dump", .flag = "--live", .since = "1.1.0" },
    .{ .command = "ui lint", .flag = "--live", .since = "1.1.0" },
    .{ .command = "ui shots", .flag = "--live", .since = "1.1.0" },
    .{ .command = "update apply", .since = "1.1.0" },
    .{ .command = "update channel", .since = "1.1.0", .not_yet_in = "1.1.0-rc.1" },
    .{ .command = "update finish-msi", .since = "1.1.0" },
    .{ .command = "update new-key", .since = "1.1.0" },
    .{ .command = "update rollback", .since = "1.1.0" },
    .{ .command = "update sign", .since = "1.1.0" },
    .{ .command = "update sign-engines", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
    .{ .command = "upgrade", .since = "1.1.0" },
    .{ .command = "weather", .since = "1.1.0", .not_yet_in = "1.1.0-rc.3" },
};

/// The first of `rows` that `typed` says and zigame `engine` lacks; null when
/// that version can be asked. `typed` is a command line without the program's
/// name, as it was typed: a renamed command under its old name
/// (`old_commands.zig`) is one the older version has.
pub fn lackedBy(rows: []const New, engine: []const u8, typed: []const []const u8) ?New {
    const line = args.parseWords(typed) catch return null;
    const words = line.positionals[0..line.positional_count];
    for (rows) |row| {
        if (row.isLackedBy(engine) and saysCommand(row, words) and saysFlag(row.flag, typed)) return row;
    }
    return null;
}

fn saysCommand(row: New, words: []const []const u8) bool {
    if (words.len == 0) return false;
    var buffer: [old_commands.max_words][]const u8 = undefined;
    const wanted = old_commands.split(&buffer, row.command);
    if (row.alone and words.len > wanted.len + 1) return false;
    for (args.usage_lines) |line| {
        if (old_commands.placesOf(line.syntax, wanted, wanted, words) != null) return true;
    }
    return false;
}

fn saysFlag(wanted: ?[]const u8, typed: []const []const u8) bool {
    const flag = wanted orelse return true;
    for (typed) |word| {
        if (std.mem.eql(u8, word[0 .. std.mem.indexOfScalar(u8, word, '=') orelse word.len], flag)) return true;
    }
    return false;
}

test {
    _ = @import("args_new_commands_tests.zig");
}
