//! Settings → Project details → **Kept from an older zigame**: a switch for
//! each thing zigame does otherwise since the version that made the game
//! (docs/PROJECT_FORMAT.md → "Behaviour"). The rows are the table's
//! (`project/behaviour.zig`), so a new change is here once it is there. A
//! project of this version's has no such group.
//!
//! What a switch shows is what `project.json` says on that frame, and a press
//! writes it at once, through `behaviour_ops.turn`.
const std = @import("std");
const dvui = @import("dvui");
const behaviour = @import("../project/behaviour.zig");
const behaviour_ops = @import("../ops/behaviour_ops.zig");
const formats = @import("../project/formats.zig");
const Session = @import("../ops/ops.zig").Session;
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const Setting = @import("settings_catalog.zig").Setting;

/// Room for every change there may be.
const most = 64;
comptime {
    if (behaviour.table.len > most) @compileError("kept_settings_group: more changes than it has room for");
}

/// What the group says about itself.
pub const about_tag = "settings.kept.about";
/// On each switch's cell, in the table's order.
pub const switch_tags = blk: {
    var tags: [most][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings.kept.{d}", .{index});
    break :blk tags;
};

/// The op's own words, as a sentence.
pub const while_playing = "T" ++ behaviour_ops.while_playing[1..] ++ ".";

pub const Group = struct {
    /// The changes the group has a switch for. One that is turned on stays
    /// until the sheet opens again, so a person can turn it back.
    offered: std.StaticBitSet(most) = .empty,
    /// The version that made the game, while the game goes on as with that one.
    made_with: [48]u8 = @splat(0),
    /// Why the last press turned nothing; empty when it did.
    problem: []const u8 = "",
    caption: [200]u8 = @splat(0),

    /// The sheet opened: nothing is kept from the last time.
    pub fn show(self: *Group, session: *Session) void {
        self.* = .{};
        self.follow(session);
    }

    /// Read what the project says now. Every frame, on any page: the search
    /// finds the group only where there is one.
    pub fn follow(self: *Group, session: *Session) void {
        const said: behaviour.Said = .in(session.project.manifest());
        var older = false;
        for (behaviour.rows(), 0..) |change, index| {
            const from_before = said.isFromBefore(change);
            older = older or from_before;
            if (from_before or !said.isOn(change)) self.offered.set(index);
        }
        if (older) {
            self.made_with = @splat(0);
            const version = said.version();
            const length = @min(version.len, self.made_with.len - 1);
            @memcpy(self.made_with[0..length], version[0..length]);
        }
        if (session.play_state == .stopped and std.mem.eql(u8, self.problem, while_playing)) self.problem = "";
    }

    /// Whether this project has the group.
    pub fn any(self: *const Group) bool {
        return self.offered.count() > 0;
    }

    /// The group, on its page. Answers what a press turned, in the words its
    /// checkpoint takes.
    pub fn draw(self: *Group, session: *Session, allocator: std.mem.Allocator) ?[]const u8 {
        if (!self.any()) return null;
        const said: behaviour.Said = .in(session.project.manifest());
        var card = rows.card(@src(), 1, Setting.kept_behaviour.info().name);
        defer card.end();
        card.setting = .kept_behaviour;
        var buffer: [256]u8 = undefined;
        card.note(@src(), 0, self.about(said, &buffer), chrome.onGlass(.weak), about_tag);
        var pressed: ?struct { change: behaviour.Change, on: bool } = null;
        for (behaviour.rows(), 0..) |change, index| {
            if (!self.offered.isSet(index)) continue;
            var text: [1024]u8 = undefined;
            var line = card.rowAt(@src(), index, null, .{
                .name = change.title,
                .help = std.fmt.bufPrint(&text, "On: {s}.\nOff, as before: {s}.", .{ change.now, change.before }) catch change.now,
            });
            var on = said.isOn(change);
            if (rows.switchCell(switch_tags[index], &on)) pressed = .{ .change = change, .on = on };
            line.end();
        }
        // After the rows: `said` is the manifest's, and a press writes another.
        const one = pressed orelse return null;
        return self.turn(session, allocator, one.change, one.on);
    }

    fn about(self: *const Group, said: behaviour.Said, buffer: []u8) []const u8 {
        const made_with = std.mem.sliceTo(&self.made_with, 0);
        const plain = "Something here stays as an older zigame did it, until you turn it on.";
        if (made_with.len == 0) return plain;
        for (behaviour.rows(), 0..) |change, index| {
            if (self.offered.isSet(index) and formats.isAfter(change.since, said.engine))
                return std.fmt.bufPrint(buffer, "This game is on zigame {s}. Where a later one does something else, what you turn on counts once the project is upgraded (/upgrade).", .{said.engine}) catch plain;
        }
        return std.fmt.bufPrint(buffer, "This game was made with zigame {s}. Where zigame does something else now, it stays as it was until you turn it on.", .{made_with}) catch plain;
    }

    fn turn(self: *Group, session: *Session, allocator: std.mem.Allocator, change: behaviour.Change, on: bool) ?[]const u8 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const caption = behaviour_ops.turn(session, arena.allocator(), change.name, on) catch |err| {
            self.problem = if (err == error.PlayInProgress) while_playing else "project.json could not be written; the log says why.";
            return null;
        } orelse return null;
        self.problem = "";
        return std.fmt.bufPrint(&self.caption, "{s}", .{caption}) catch "Behaviour turned";
    }
};

test {
    _ = @import("kept_settings_group_tests.zig");
}
