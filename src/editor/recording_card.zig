//! **What a finished recording says**, drawn the same in both places a person
//! may look: the notice over the picture (`preview_recording.zig`) and the
//! card in the chat (`chat_play_cards.zig`). Its picture, how long it is, how
//! far its video is, and what can be done with it: **Watch** plays it in the
//! preview, **Show in folder** opens where the video is, **Attach to chat**
//! puts its name in the message box.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const thumbnail = @import("thumbnail.zig");
const theme_dvui = @import("theme_dvui.zig");
const assets_sheet = @import("assets_sheet.zig");
const recordings = @import("recordings.zig");

const Item = recordings.Item;

/// What was pressed.
pub const Action = enum { watch, show, attach, make, corner };

/// The names a test presses the controls of one place by.
pub const Tags = struct {
    watch: ?[]const u8 = null,
    show: ?[]const u8 = null,
    attach: ?[]const u8 = null,
    make: ?[]const u8 = null,
    corner: ?[]const u8 = null,
    progress: ?[]const u8 = null,
};

pub const Look = struct {
    /// The width everything is drawn into, logical.
    width: f32,
    /// The picture's slot; it is 16:9.
    still_width: f32,
    /// The small button at the end of the title's row: the notice's ✕, the
    /// chat card's check.
    corner: Corner,
    tags: Tags = .{},
};

pub const Corner = struct { icon: []const u8, tip: []const u8, disabled: bool = false };

/// The narrowest the three buttons stand on one row.
pub const one_row_width: f32 = 304;

/// Whether `width` takes the buttons on two rows.
pub fn stacked(width: f32) bool {
    return width < one_row_width;
}

/// How tall `draw` comes out, for a panel that is given its rect.
pub fn height(look: Look, item: *const Item) f32 {
    const theme = ds.tokens.current;
    const gap = layout.snap(theme.space_sm);
    const one = layout.control_height;
    const rows: f32 = if (stacked(look.width)) 2 * one + gap else one;
    var buffer: [240]u8 = undefined;
    const beside = look.width - layout.snap(look.still_width) - layout.snap(theme.space_md);
    const between = layout.snap(theme.space_2xs);
    var words = one + between + wordsHeight(statusText(&buffer, item), beside);
    const recorder = recorderText(&buffer, item);
    if (recorder.len > 0) words += between + wordsHeight(recorder, beside);
    if (hasBar(item)) words += between + barHeight();
    return @max(stillHeight(look.still_width), words) + gap + rows;
}

/// How tall `words` wrapped to `width` come out, in the size a status is set in:
/// broken where the text widget breaks them, at the last space of what fits.
pub fn wordsHeight(words: []const u8, width: f32) f32 {
    const font = ds.font(ds.tokens.current.font_size_md);
    // The column's edges are on whole pixels, so it may be a hair narrower.
    const room = width - 0.5;
    var lines: f32 = 1;
    var rest = words;
    while (true) : (lines += 1) {
        var end: usize = rest.len;
        _ = font.textSizeEx(rest, .{ .max_width = room, .end_idx = &end });
        if (end >= rest.len) break;
        // The letter after what fits may be the space.
        const space = std.mem.lastIndexOfScalar(u8, rest[0 .. end + 1], ' ');
        end = if (space) |at| at + 1 else @max(end, std.unicode.utf8ByteSequenceLength(rest[0]) catch 1);
        if (end >= rest.len) break;
        rest = rest[end..];
    }
    // From one line to the next is their pitch, more than the letters are tall:
    // counted by the letters alone, a panel cut the tails off the last line.
    return (lines - 1) * font.lineHeight() + font.textHeight();
}

fn stillHeight(width: f32) f32 {
    return layout.snap(width * 9 / 16);
}

/// Draw `item` and answer what was pressed.
pub fn draw(src: std.builtin.SourceLocation, item: *const Item, look: Look, id_extra: usize) ?Action {
    const theme = ds.tokens.current;
    const gap = layout.snap(theme.space_sm);
    var pressed: ?Action = null;
    var column = dvui.box(src, .{ .dir = .vertical, .gap = gap }, .{ .id_extra = id_extra, .expand = .horizontal });
    defer column.deinit();
    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_md) }, .{ .expand = .horizontal });
        defer head.deinit();
        {
            // A box as tall as the row, the picture at its top: it belongs
            // beside the title, not on the centre line of words that take more
            // lines than it is tall.
            var lead = dvui.box(@src(), .{}, .{ .expand = .vertical });
            defer lead.deinit();
            drawStill(item, look.still_width);
        }
        // As tall as the picture, its words from the top.
        var side = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .both });
        defer side.deinit();
        {
            var title = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal });
            defer title.deinit();
            var buffer: [48]u8 = undefined;
            dvui.labelNoFmt(@src(), titleText(&buffer, item), .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
                .padding = .{},
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
            const wrap_rect = wrap.data().rectScale().r;
            var corner = ds.iconButtonSource(@src(), ds.Source.namedIcon("recording_corner", look.corner.icon)).variant(.ghost).size(.sm).disabled(look.corner.disabled);
            if (look.tags.corner) |tag| corner = corner.tag(tag);
            if (corner.draw()) pressed = .corner;
            wrap.deinit();
            ds.tooltip(@src(), wrap_rect).text(look.corner.tip).draw();
        }
        var recorder_buffer: [120]u8 = undefined;
        const recorder = recorderText(&recorder_buffer, item);
        if (recorder.len > 0) theme_dvui.words(@src(), recorder, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_secondary },
            .padding = .{},
        });
        var status_buffer: [240]u8 = undefined;
        theme_dvui.words(@src(), statusText(&status_buffer, item), .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (item.state == .failed) theme.warning else theme.text_secondary },
            .padding = .{},
        });
        if (hasBar(item)) drawBar(item.progress(), look.tags.progress);
    }
    const two_rows = stacked(look.width);
    // One group: its buttons are not columns under the picture and the words.
    var actions = dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{ .expand = .horizontal });
    defer actions.deinit();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal });
        defer row.deinit();
        if (button(@src(), "Watch", .filled, look.tags.watch)) pressed = .watch;
        switch (item.state) {
            .none, .failed => if (button(@src(), if (item.state == .none) "Make video" else "Try again", .outlined, look.tags.make)) {
                pressed = .make;
            },
            .waiting, .making, .ready => {
                var show = layout.button(@src(), "Show in folder", .outlined).disabled(item.state != .ready);
                if (look.tags.show) |tag| show = show.tag(tag);
                if (show.draw()) pressed = .show;
            },
        }
        if (!two_rows and button(@src(), "Attach to chat", .ghost, look.tags.attach)) pressed = .attach;
    }
    if (two_rows) {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal });
        defer row.deinit();
        if (button(@src(), "Attach to chat", .ghost, look.tags.attach)) pressed = .attach;
    }
    return pressed;
}

fn button(src: std.builtin.SourceLocation, label: []const u8, variant: ds.tokens.Variant, tag: ?[]const u8) bool {
    var made = layout.button(src, label, variant);
    if (tag) |name| made = made.tag(name);
    return made.draw();
}

fn drawStill(item: *const Item, width: f32) void {
    const theme = ds.tokens.current;
    const slot: dvui.Size = .{ .w = layout.snap(width), .h = stillHeight(width) };
    const corners = dvui.CornerRect.round(theme.radius_sm);
    if (item.still.len > 0 and thumbnail.draw(@src(), item.still, slot, .{ .corners = corners })) return;
    var plate = dvui.box(@src(), .{}, .{
        .min_size_content = slot,
        .max_size_content = .size(slot),
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = corners,
    });
    defer plate.deinit();
    const side = layout.snap(@max(theme.icon_md, @round(slot.h / 3)));
    if (ds.Source.namedIcon("recording_plate", ds.icons.video).resolveToTvg()) |resolved| {
        dvui.icon(@src(), resolved.name, resolved.bytes, .{
            .fill_color = .{ .color = theme.text_ghost },
            .stroke_color = .{ .color = theme.text_ghost },
        }, .{ .min_size_content = .{ .w = side, .h = side }, .gravity_x = 0.5, .gravity_y = 0.5 });
    }
}

/// Whether a bar under the words says how much of the video is made.
fn hasBar(item: *const Item) bool {
    return item.state == .waiting or item.state == .making;
}

/// What `drawBar` takes: the room over it, and itself.
fn barHeight() f32 {
    return 2 * layout.snap(ds.tokens.current.space_2xs);
}

/// How much is made, as wide as the column it is in. The part that is made is
/// painted, not a box of its own: a filled box's lone child is expected in its
/// middle (`ui_lint.centred`), and this one starts at its left.
fn drawBar(fraction: f32, tag: ?[]const u8) void {
    const theme = ds.tokens.current;
    const thick = layout.snap(theme.space_2xs);
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = thick },
        .max_size_content = .height(thick),
        .margin = .{ .y = layout.snap(theme.space_2xs) },
        .background = true,
        .color_fill = .{ .color = theme.surface_3 },
        .corners = dvui.CornerRect.round(thick / 2),
        .tag = tag,
    });
    defer bar.deinit();
    if (!(fraction > 0)) return;
    const area = bar.data().contentRectScale().r;
    const made: dvui.Rect.Physical = .{ .x = area.x, .y = area.y, .w = @floor(@min(area.w, @max(area.h, area.w * fraction))), .h = area.h };
    made.fill(dvui.CornerRect.Physical.round(area.h / 2), .{ .color = .{ .color = theme.accent } });
}

/// "Recorded 0:12".
pub fn titleText(buffer: []u8, item: *const Item) []const u8 {
    var clock_buffer: [24]u8 = undefined;
    return std.fmt.bufPrint(buffer, "Recorded {s}", .{clock(&clock_buffer, item.frames)}) catch "Recorded";
}

/// Which zigame recorded it, when that is another one, and what that means for
/// Watch and the video: "" for one of this zigame's own.
pub fn recorderText(buffer: []u8, item: *const Item) []const u8 {
    const version = item.recorder();
    if (version.len == 0) return "";
    return std.fmt.bufPrint(buffer, "Recorded on zigame {s}, so it may play out differently here", .{version}) catch "";
}

/// How far the video is, in a sentence of its own.
pub fn statusText(buffer: []u8, item: *const Item) []const u8 {
    var size_buffer: [assets_sheet.max_size_text]u8 = undefined;
    return switch (item.state) {
        .none => "No video has been made of it here",
        .waiting => "Making the video…",
        .making => if (item.total == 0)
            "Making the video…"
        else
            std.fmt.bufPrint(buffer, "Making the video… {d}%", .{item.done * 100 / item.total}) catch "Making the video…",
        .ready => std.fmt.bufPrint(buffer, "Video ready · {s} · {s}", .{
            if (std.ascii.endsWithIgnoreCase(item.video(), ".mp4")) "MP4" else "AVI",
            assets_sheet.sizeText(&size_buffer, item.bytes),
        }) catch "Video ready",
        .failed => std.fmt.bufPrint(buffer, "No video: {s}", .{item.reason()}) catch "The video could not be made",
    };
}

/// Frames of play as minutes and seconds, `0:07`.
pub fn clock(buffer: []u8, frames: u64) []const u8 {
    const seconds = frames / recordings.frames_per_second;
    return std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 }) catch "0:00";
}
