//! **Settings → General → Lanes** — the person's kept lane copies.
//! A lane
//! taken away keeps its work as a fork (`lane_rm`); this section says how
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
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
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

    /// The section's rows. Answers the status strip's words when the person
    /// changed something (or was refused).
    pub fn draw(self: *Section, session: *Session, allocator: Allocator) ?[]const u8 {
        const theme = ds.tokens.current;
        var picked: ?usize = null;
        {
            // Its own group, like the Agent's compaction row: words and a row
            // of choices are not a property row (`ui_lint` → column).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            {
                var choices = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .gravity_x = 1, .gravity_y = 0.5 });
                defer choices.deinit();
                for (limit_choices, 0..) |choice, index| {
                    const chosen = self.max_kept == choice;
                    if (ds.button(@src(), limit_labels[index]).tag(limit_tags[index]).idExtra(index).variant(if (chosen) .filled else .outlined).size(.sm).draw()) {
                        if (!chosen) picked = index;
                    }
                }
            }
            theme_dvui.words(@src(), "Lane copies kept", .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
        }
        var toggled = false;
        var upload = self.upload;
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            // `ds.checkbox` has no `tag` door: the tag goes on a wrapper of one
            // control height, as the sheet's Reduced transparency does.
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .gravity_y = 0.5,
                .tag = upload_tag,
            });
            toggled = ds.checkbox(@src(), &upload).size(.sm).label("Upload each to the project's git remote").draw();
            cell.deinit();
        }
        var caption_buffer: [240]u8 = undefined;
        caption(@src(), 0, captionText(&caption_buffer, self));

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

/// The words under the rows: what the limit does, and where an upload goes.
pub fn captionText(buffer: []u8, section: *const Section) []const u8 {
    const remote_words = if (section.remote_len > 0)
        std.fmt.bufPrint(buffer[160..], "Uploads go to {s}.", .{section.remote()}) catch "Uploads go to the project's remote."
    else
        "The project has no git remote, so nothing is uploaded.";
    const nowhere = if (section.has_file or !section.read) "" else " This build keeps no settings file, so they stay as they are.";
    return std.fmt.bufPrint(buffer[0..160], "A lane taken away is kept as a fork; past this many the oldest lane copies are deleted, never your own forks. {s}{s}", .{ remote_words, nowhere }) catch
        "A lane taken away is kept as a fork; past this many the oldest lane copies are deleted, never your own forks.";
}

/// Words of explanation under a control, wrapped at the sheet's width, as
/// the sheet's own captions are.
fn caption(src: std.builtin.SourceLocation, index: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    theme_dvui.words(src, text, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
}

/// The top margin that puts `box`'s first child on a whole physical pixel:
/// the sheet's `gridPad`, for a row under a font-tall heading.
fn gridPad(box: *dvui.BoxWidget) f32 {
    const scale = dvui.windowNaturalScale();
    if (!(scale > 0)) return 0;
    const top = box.data().contentRectScale().r.y;
    const up = @ceil(top - 0.01) - top;
    return if (up > 0.01) up / scale else 0;
}

test {
    _ = @import("lanes_settings_page_tests.zig");
}
