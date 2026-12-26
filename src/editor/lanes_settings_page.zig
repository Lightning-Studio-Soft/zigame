//! **Settings → Lanes** — the person's kept lane copies.
//! A lane
//! taken away keeps its work as a fork (`lane_rm`); this page says how
//! many such forks are kept, the oldest past it deleted when the next is kept
//! and the person's own forks never, and whether each is pushed to the
//! project's git remote.
//!
//! One `ops` function behind every door: the same `lane_keep` the CLI
//! (`zigame lanes <dir> keep`) and `/lane_keep` run, the person's alone (it
//! is in `forbidden_tool_names`: the upload reaches the network with their
//! credentials). Read when the sheet opens and after each change, never on
//! the draw path (it asks git for the remote and the kept forks). A change is
//! a status-strip notice, never a checkpoint: the settings are the person's
//! own file beside `signing.json`, not the project's.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const rows = @import("settings_rows.zig");
const keep = @import("../lanes/keep.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.settings);

const Allocator = std.mem.Allocator;

/// The limits offered as buttons; any other (from the CLI) leaves none filled.
pub const limit_choices = [_]u32{ 0, 5, 20, 50, 100 };
pub const limit_labels = [_][]const u8{ "None", "5", "20", "50", "100" };
/// The tags a test clicks.
pub const limit_tags = [_][]const u8{ "settings.lanes.keep-0", "settings.lanes.keep-5", "settings.lanes.keep-20", "settings.lanes.keep-50", "settings.lanes.keep-100" };
pub const upload_tag = "settings.lanes.upload";

/// What the section knows, read by `show`.
pub const Section = struct {
    read: bool = false,
    max_kept: u32 = keep.default_max_kept,
    upload: bool = false,
    /// The settings have a file to live in (none in a test build).
    has_file: bool = false,
    kept_count: usize = 0,
    remote_buffer: [64]u8 = @splat(0),
    remote_len: usize = 0,
    note_buffer: [200]u8 = @splat(0),
    note_len: usize = 0,
    scroll: dvui.ScrollInfo = .{},

    /// Read the settings, the remote and the kept count (`lane_keep` with
    /// nothing to change): the sheet's `show`, and after each change.
    pub fn show(self: *Section, session: *Session, allocator: Allocator) void {
        const answer = session.ops().laneKeep(allocator, .{}) catch |err| {
            log.warn("lanes: the kept-copies settings were not read ({s})", .{@errorName(err)});
            return;
        };
        defer answer.deinit();
        self.take(answer);
    }

    fn take(self: *Section, answer: api.LaneKeepAnswer) void {
        self.read = true;
        self.max_kept = answer.max_kept;
        self.upload = answer.upload;
        self.has_file = answer.file.len > 0;
        self.kept_count = answer.kept.len;
        self.remote_len = @min(answer.remote.len, self.remote_buffer.len);
        @memcpy(self.remote_buffer[0..self.remote_len], answer.remote[0..self.remote_len]);
    }

    pub fn remote(self: *const Section) []const u8 {
        return self.remote_buffer[0..self.remote_len];
    }

    /// The page. Answers the status strip's words when the person changed
    /// something (or was refused).
    pub fn draw(self: *Section, session: *Session, allocator: Allocator, height: f32) ?[]const u8 {
        var picked: ?usize = null;
        var toggled = false;
        var upload = self.upload;
        {
            const body = rows.body(@src(), &self.scroll, height, "lanes.viewport");
            defer body.end();
            var card = rows.card(@src(), 0, null);
            defer card.end();
            {
                var line = card.row(@src(), .lanes_kept, .{ .control = .wide, .help = kept_help });
                defer line.end();
                for (limit_choices, 0..) |choice, index| {
                    const chosen = self.max_kept == choice;
                    if (ds.button(@src(), limit_labels[index]).tag(limit_tags[index]).idExtra(index).variant(if (chosen) .filled else .outlined).size(.sm).draw()) {
                        if (!chosen) picked = index;
                    }
                }
            }
            var buffer: [240]u8 = undefined;
            var line = card.row(@src(), .lanes_upload, .{ .help = captionText(&buffer, self) });
            defer line.end();
            toggled = rows.switchCell(upload_tag, &upload);
        }
        if (picked) |index| return self.change(session, allocator, .{ .max_kept = limit_choices[index] });
        if (toggled) return self.change(session, allocator, .{ .upload = upload });
        return null;
    }

    fn change(self: *Section, session: *Session, allocator: Allocator, request: api.LaneKeepRequest) ?[]const u8 {
        const answer = session.ops().laneKeep(allocator, request) catch |err| {
            log.warn("lanes: the kept-copies settings were not changed ({s})", .{@errorName(err)});
            return self.note("Lane settings not changed ({s})", .{@errorName(err)});
        };
        defer answer.deinit();
        self.take(answer);
        if (answer.refused.len > 0) return self.note("Lane settings not changed: {s}", .{answer.refused});
        if (request.max_kept) |max| {
            if (max == 0) return self.note("No lane copies are kept: the next lane taken away deletes them", .{});
            return self.note("Up to {d} lane copies are kept, from the next lane taken away", .{max});
        }
        if (!answer.upload) return self.note("Lane copies are not uploaded", .{});
        if (answer.remote.len == 0) return self.note("Lane copies will be uploaded, but {s}", .{keep.no_remote_sentence});
        return self.note("Each lane copy kept is uploaded to {s}", .{answer.remote});
    }

    fn note(self: *Section, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.note_buffer, format, args) catch "Lane settings changed";
        self.note_len = text.len;
        return self.note_buffer[0..self.note_len];
    }
};

const kept_help = "A lane taken away is kept as a fork; past this many the oldest lane copies are deleted, never your own forks.";

/// The words under the upload switch: where an upload goes.
pub fn captionText(buffer: []u8, section: *const Section) []const u8 {
    const nowhere = if (section.has_file or !section.read) "" else " This build keeps no settings file, so these stay as they are.";
    if (section.remote_len == 0) return if (nowhere.len > 0)
        "The project has no git remote, so nothing is uploaded. This build keeps no settings file, so these stay as they are."
    else
        "The project has no git remote, so nothing is uploaded.";
    return std.fmt.bufPrint(buffer, "Uploads go to {s}.{s}", .{ section.remote(), nowhere }) catch "Uploads go to the project's remote.";
}

test {
    _ = @import("lanes_settings_page_tests.zig");
}
