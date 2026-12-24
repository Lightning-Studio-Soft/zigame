//! **The session's mix** (Settings → Audio, docs/AUDIO.md → "Buses"): one
//! slider per bus the project declares, read through `ops.getBuses` and
//! written through `ops.setBusVolume`, the pair `zigame` and the agent use.
//! `master` comes first, because it turns everything down. Each strip ends in
//! a **meter**: the RMS of the bus's last 50 ms on a −60…0 dB bar, re-read
//! every frame the page is open (docs/AUDIO.md → "Meters").
//!
//! ⚠ **A bus volume is a session value, not a file.** It lasts as long as the
//! session; `project.json` says where a bus STARTS (`audio_settings_page.zig`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.settings);

const Allocator = std.mem.Allocator;

/// The FIRST bus slider drawn, which is the one a scenario drags (a dvui tag
/// has to be unique within a frame).
pub const first_bus_tag = "settings-bus";
/// Buses held at once — `audio/buses.zig`'s cap, restated so this file does not
/// size itself from another module's number by accident.
pub const max_buses: usize = 16;
/// Longest bus name.
pub const max_name_len: usize = 31;
/// The loudest a slider may ask for. 1 is the file as recorded; above that is
/// gain, and 2 is as far as a mixer slider should ever let somebody go.
pub const max_volume: f32 = 2;
/// Each strip's meter FILL, by row (it is only drawn while the bus sounds).
pub const meter_tags = blk: {
    var tags: [max_buses][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings-meter-{d}", .{index});
    break :blk tags;
};

/// One mix bus, as `ops.getBuses` reported it. Fixed storage: the mix is a
/// field of the sheet and a refresh must not allocate.
pub const Bus = struct {
    name_text: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    volume: f32 = 1,
    /// The strip's meter as the op last reported it (linear RMS / peak).
    rms: f32 = 0,
    peak: f32 = 0,

    pub fn name(self: *const Bus) []const u8 {
        return self.name_text[0..self.name_len];
    }
};

/// **The bus a slider fraction means.** The slider runs `0 … max_volume`, so
/// the fraction and the gain are not the same number, and the two directions
/// have to agree or a slider walks every time it is drawn.
///
/// ```zig
/// const gain = settings_mix.volumeFromFraction(0.5); // 1.0
/// ```
pub fn volumeFromFraction(fraction: f32) f32 {
    return std.math.clamp(fraction, 0, 1) * max_volume;
}

pub fn fractionFromVolume(volume: f32) f32 {
    if (!std.math.isFinite(volume)) return 0;
    return std.math.clamp(volume / max_volume, 0, 1);
}

/// The quietest level a meter shows: anything below −60 dBFS is an empty bar.
pub const meter_floor_db: f32 = -60;

/// **How much of a meter bar a level fills**: its decibels on a −60…0 dBFS
/// scale, so a quiet bus still moves the bar and full scale fills it. 0 for
/// silence (and for anything not a number).
pub fn meterFraction(level: f32) f32 {
    if (!std.math.isFinite(level) or !(level > 0)) return 0;
    const decibels = 20 * std.math.log10(level);
    return std.math.clamp((decibels - meter_floor_db) / -meter_floor_db, 0, 1);
}

/// A slider moved: which bus, and what was asked of it.
pub const Moved = struct { bus: usize, volume: f32 };

pub const Mix = struct {
    buses: [max_buses]Bus = @splat(.{}),
    count: usize = 0,

    /// Re-read the buses — on open and after every write, so what the page
    /// shows is what the mixer holds.
    pub fn refresh(self: *Mix, session: *Session, allocator: Allocator) void {
        const list = session.ops().getBuses(allocator) catch |err| {
            log.warn("/settings: {s}", .{@errorName(err)});
            return;
        };
        defer Session.freeBuses(allocator, list);
        self.count = 0;
        for (list) |row| {
            if (self.count >= max_buses) break;
            var bus: Bus = .{ .volume = row.volume, .rms = row.rms, .peak = row.peak };
            const taken = @min(row.name.len, max_name_len);
            @memcpy(bus.name_text[0..taken], row.name[0..taken]);
            bus.name_len = @intCast(taken);
            self.buses[self.count] = bus;
            self.count += 1;
        }
    }

    pub fn slice(self: *const Mix) []const Bus {
        return self.buses[0..self.count];
    }

    /// A bus by name, or null — what a test asks after a drag.
    pub fn find(self: *const Mix, name: []const u8) ?*const Bus {
        for (self.buses[0..self.count]) |*bus| {
            if (std.mem.eql(u8, bus.name(), name)) return bus;
        }
        return null;
    }

    /// Re-read ONLY the meters (the volumes are the page's own until a slider
    /// moves), every frame the mix is drawn. Answers whether any strip is
    /// sounding, so the pane keeps redrawing while it does.
    fn refreshLevels(self: *Mix, session: *Session, allocator: Allocator) bool {
        // The list on the stack: a heap list every frame is what made the open
        // page allocate on every frame it drew. The most strips there are,
        // with their names, fit with room to spare; a bigger mix would still
        // read, from the heap.
        var buffer: [4096]u8 = undefined;
        var scratch: std.heap.BufferFirstAllocator = .init(&buffer, allocator);
        const list = session.ops().getBuses(scratch.allocator()) catch return false;
        defer Session.freeBuses(scratch.allocator(), list);
        var sounding = false;
        for (self.buses[0..self.count]) |*bus| {
            for (list) |row| {
                if (!std.mem.eql(u8, row.name, bus.name())) continue;
                bus.rms = row.rms;
                bus.peak = row.peak;
                if (row.rms > 0) sounding = true;
                break;
            }
        }
        return sounding;
    }

    /// The card: one slider per bus. Answers the bus a slider moved.
    pub fn draw(self: *Mix, session: *Session, allocator: Allocator) ?Moved {
        const theme = ds.tokens.current;
        const setting = @import("settings_catalog.zig").Setting.preview_mix;
        var card = rows.card(@src(), 0x100, setting.info().name);
        defer card.end();
        card.setting = setting;
        if (self.count == 0) {
            card.note(@src(), 0, "Sound did not start in this session; the log says why.", chrome.onGlass(.weak), null);
            return null;
        }
        card.note(@src(), 1, setting.info().help, chrome.onGlass(.weak), null);
        // Live meters: a sounding strip keeps the frame coming.
        if (self.refreshLevels(session, allocator)) dvui.refresh(null, @src(), null);
        var moved: ?Moved = null;
        for (self.buses[0..self.count], 0..) |*bus, index| {
            var line = card.rowAt(@src(), index, null, .{ .name = bus.name(), .name_is_path = true, .control = .wide });
            defer line.end();
            var fraction = fractionFromVolume(bus.volume);
            const across = layout.snap(slider_width);
            const gap = layout.snap(theme.space_sm);
            // On the narrowest page the number and the meter are under the
            // slider: it asks for all its width itself, and they would get none.
            const given = line.cell.data().contentRect().w;
            const parted = line.stacked and given > 0 and given < across + value_column + layout.snap(meter_width) + 4 * gap;
            const parts = if (parted) dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{ .expand = .horizontal }) else null;
            defer if (parts) |box| box.deinit();
            var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = if (line.stacked) .horizontal else .none,
                .min_size_content = .{ .w = if (line.stacked) 0 else across, .h = if (parted) layout.snap(layout.control_height) else 0 },
                .max_size_content = .{ .w = if (line.stacked) dvui.max_float_safe else across, .h = dvui.max_float_safe },
                .gravity_y = if (parted) 0 else 0.5,
                .tag = if (index == 0) first_bus_tag else null,
            });
            const slid = ds.slider(@src(), &fraction).size(.sm).idExtra(index).expand(.horizontal).draw();
            track.deinit();
            const under = if (parted) dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{}) else null;
            var value_buffer: [16]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&value_buffer, "{d:.2}", .{bus.volume}) catch "", .{}, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = chrome.onGlass(.weak) },
                .min_size_content = .{ .w = value_column, .h = 0 },
                .max_size_content = .{ .w = value_column, .h = dvui.max_float_safe },
                .gravity_y = 0.5,
            });
            meter(index, bus.rms);
            if (under) |box| box.deinit();
            if (!slid) continue;
            const volume = volumeFromFraction(fraction);
            session.ops().setBusVolume(.{ .bus = bus.name(), .volume = volume }) catch |err| {
                log.err("/settings: {s}: {s}", .{ bus.name(), @errorName(err) });
                continue;
            };
            moved = .{ .bus = index, .volume = volume };
        }
        // Read the mixer back rather than believing the slider: only the
        // engine knows what it clamped.
        if (moved != null) self.refresh(session, allocator);
        return moved;
    }
};

const slider_width: f32 = 160;
/// The readout, fixed so the sliders share one right edge down the list.
const value_column: f32 = 40;

/// The meter at the end of each strip: its width and its bar's height.
pub const meter_width: f32 = 48;
const meter_height: f32 = 6;

/// **One strip's meter**: a track the width of `meter_width` and a fill as far
/// as the level's decibels reach on it (`meterFraction`). The fill is PAINTED
/// inside the track rather than being a box of its own — a filled box's lone
/// child is expected in its middle (`ui_lint.centred`), and a meter's fill is
/// deliberately at its left — and its right edge is rounded down onto the
/// physical grid, so the bar never blurs at 175 %. The fill carries its tag by
/// hand (`meter_tags`); a silent strip draws the empty track only.
fn meter(index: usize, rms: f32) void {
    const theme = ds.tokens.current;
    const across = layout.snap(meter_width);
    const down = layout.snap(meter_height);
    var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .min_size_content = .{ .w = across, .h = down },
        .max_size_content = .{ .w = across, .h = down },
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = theme.surface_3 },
        .corners = dvui.CornerRect.round(layout.snap(2)),
    });
    defer track.deinit();
    const fraction = meterFraction(rms);
    if (!(fraction > 0)) return;
    const area = track.data().contentRectScale().r;
    const filled = @floor(area.w * fraction);
    if (!(filled > 0)) return;
    const bar: dvui.Rect.Physical = .{ .x = area.x, .y = area.y, .w = filled, .h = area.h };
    bar.fill(dvui.CornerRect.Physical.round(@round(2 * dvui.windowNaturalScale())), .{ .color = .{ .color = theme.accent } });
    if (index < meter_tags.len) dvui.tag(meter_tags[index], .{ .id = track.data().id, .rect = bar, .visible = true });
}
