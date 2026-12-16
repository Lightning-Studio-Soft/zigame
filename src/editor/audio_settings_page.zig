//! Drafted project bus names and starting gains. Apply uses the shared operation.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const model = @import("../project/audio_settings.zig");
const Session = @import("../ops/ops.zig").Session;
const capacity = model.max_buses + 1;
const fixed_names = [_][]const u8{"master"} ++ model.builtin_names;
const Name = [model.max_name_bytes + 1]u8;
const name_tags = tags("audio.name.");
const gain_tags = tags("audio.gain.");
const remove_tags = tags("audio.remove.");

fn tags(comptime prefix: []const u8) [capacity][]const u8 {
    var result: [capacity][]const u8 = undefined;
    for (0..capacity) |index| result[index] = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return result;
}

pub const Page = struct {
    names: [capacity]Name = @splat(@splat(0)),
    gains: [capacity][64]u8 = @splat(@splat(0)),
    count: usize = 0,
    original: [capacity]Name = @splat(@splat(0)),
    original_count: usize = 0,
    problem: []const u8 = "",
    scroll_to_end: u8 = 0,
    scroll: dvui.ScrollInfo = .{},

    /// Load saved values; runtime mixer changes are deliberately separate.
    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.problem = "";
        const json = session.ops().getAudioSettings(allocator) catch {
            self.problem = "Audio settings could not be read.";
            return;
        };
        defer allocator.free(json);
        const parsed = std.json.parseFromSlice(model.Settings, allocator, json, .{}) catch {
            self.problem = "Audio settings could not be read.";
            return;
        };
        defer parsed.deinit();
        self.count = 0;
        for (fixed_names) |bus_name| self.append(bus_name, parsed.value.buses.map.get(bus_name) orelse 1);
        var entries = parsed.value.buses.map.iterator();
        while (entries.next()) |entry| {
            if (!model.isBuiltin(entry.key_ptr.*)) self.append(entry.key_ptr.*, entry.value_ptr.*);
        }
        self.original = self.names;
        self.original_count = self.count;
    }

    fn append(self: *Page, bus_name: []const u8, gain: f32) void {
        if (self.count >= capacity) return;
        const index = self.count;
        self.names[index] = @splat(0);
        @memcpy(self.names[index][0..bus_name.len], bus_name);
        self.gains[index] = @splat(0);
        _ = std.fmt.bufPrint(&self.gains[index], "{d}", .{gain}) catch "";
        self.count += 1;
    }

    fn name(self: *const Page, index: usize) []const u8 {
        return std.mem.sliceTo(&self.names[index], 0);
    }

    fn contains(self: *const Page, bus_name: []const u8) bool {
        for (0..self.count) |index| if (std.mem.eql(u8, bus_name, self.name(index))) return true;
        return false;
    }

    fn add(self: *Page) void {
        if (self.count >= capacity) return;
        var index: usize = 1;
        while (index <= capacity) : (index += 1) {
            var buffer: Name = @splat(0);
            const bus_name = std.fmt.bufPrint(&buffer, "bus{d}", .{index}) catch return;
            if (self.contains(bus_name)) continue;
            self.append(bus_name, 1);
            self.scroll_to_end = 3;
            return;
        }
    }

    fn remove(self: *Page, index: usize) void {
        if (index < fixed_names.len or index >= self.count) return;
        for (index..self.count - 1) |next| {
            self.names[next] = self.names[next + 1];
            self.gains[next] = self.gains[next + 1];
        }
        self.count -= 1;
    }

    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.save(session, allocator) catch |err| {
            self.problem = switch (err) {
                error.InvalidAudioSettings, error.InvalidCharacter, error.InvalidField => "Use unique bus names and gains of zero or more.",
                error.PlayInProgress => "Stop the preview before applying.",
                error.OutOfMemory => "Not enough memory to save settings.",
                else => "Audio settings could not be saved.",
            };
            return false;
        };
        self.show(session, allocator);
        return true;
    }

    fn save(self: *Page, session: *Session, allocator: std.mem.Allocator) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var settings: model.Settings = .{};
        for (0..self.count) |index| {
            const bus_name = self.name(index);
            if (settings.buses.map.contains(bus_name)) return error.InvalidAudioSettings;
            const gain = try std.fmt.parseFloat(f32, std.mem.sliceTo(&self.gains[index], 0));
            try settings.buses.map.put(scratch, bus_name, gain);
        }
        try settings.validate();
        var values: std.json.ObjectMap = .empty;
        for (0..self.original_count) |index| {
            const old_name = std.mem.sliceTo(&self.original[index], 0);
            if (!self.contains(old_name)) try values.put(scratch, old_name, .null);
        }
        var entries = settings.buses.map.iterator();
        while (entries.next()) |entry| try values.put(scratch, entry.key_ptr.*, .{ .float = entry.value_ptr.* });
        var patch: std.json.ObjectMap = .empty;
        try patch.put(scratch, "buses", .{ .object = values });
        var writer: std.Io.Writer.Allocating = .init(scratch);
        try std.json.Stringify.value(std.json.Value{ .object = patch }, .{}, &writer.writer);
        try session.ops().setAudioSettings(writer.written());
    }

    /// True only after Apply saves and replaces the stopped preview mixer.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, rect: dvui.Rect) bool {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "audio.viewport" });
            defer viewport.deinit();
            {
                var heading = row(@src(), 0, layout.control_height);
                defer heading.deinit();
                rowLabel(@src(), "Starting volumes", 0);
                ds.spacer(@src());
                if (ds.button(@src(), "Add bus").tag("audio.add").disabled(self.count == capacity).size(.sm).draw()) self.add();
            }
            if (self.scroll_to_end > 0) {
                self.scroll_to_end -= 1;
                self.scroll.scrollToOffset(.vertical, self.scroll.scrollMax(.vertical));
            }
            // Scrolling subtracts this offset from every row. Snap the frame's
            // offset so text-field borders stay on whole pixels at 175%.
            var scroll = dvui.scrollArea(@src(), .{
                .scroll_info = &self.scroll,
                .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) },
                .vertical_bar = .auto_overlay,
            }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            const gap = layout.snap(theme.space_sm);
            const remove_width = layout.snap(40);
            const width = viewport.data().contentRect().w - remove_width - 2 * gap;
            const name_width = layout.snapDown(width * 0.6);
            const gain_width = width - name_width;
            {
                var headings = row(@src(), 0, layout.control_height);
                defer headings.deinit();
                label(@src(), "Bus", name_width);
                _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = gap } });
                label(@src(), "Gain", gain_width);
            }
            var removed: ?usize = null;
            for (0..self.count) |index| {
                var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
                defer line.deinit();
                {
                    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = name_width, .h = layout.snap(40) }, .max_size_content = .{ .w = name_width, .h = layout.snap(40) }, .tag = name_tags[index] });
                    defer cell.deinit();
                    if (index < fixed_names.len) label(@src(), self.name(index), name_width) else _ = drawer.textFieldEx(@src(), 0x900 + index, &self.names[index], .{ .fill_cell = true });
                }
                {
                    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = gain_width, .h = layout.snap(40) }, .max_size_content = .{ .w = gain_width, .h = layout.snap(40) }, .tag = gain_tags[index] });
                    defer cell.deinit();
                    _ = drawer.textFieldEx(@src(), 0xa00 + index, &self.gains[index], .{ .fill_cell = true });
                }
                if (index >= fixed_names.len and ds.iconButton(@src(), "remove_bus", ds.icons.x).idExtra(index).tag(remove_tags[index]).size(.lg).variant(.ghost).draw()) removed = index;
            }
            if (removed) |index| self.remove(index);
        }
        {
            var status = row(@src(), 0, 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else "1 = original volume. Apply while stopped.", .{}, .{ .gravity_y = 0.5, .tag = if (self.problem.len > 0) "audio.problem" else null, .font = ds.font(theme.font_size_md), .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else chrome.onGlass(.weak) } });
        }
        return ds.button(@src(), "Apply audio settings").tag("audio.apply").variant(.filled).size(.sm).draw() and self.apply(session, allocator);
    }
};

fn row(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

// A table cell: no inset, so the grid's columns start at its own edge. A row label or a
// heading of the page is `rowLabel`.
fn label(src: std.builtin.SourceLocation, text: []const u8, width: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .padding = .{}, .margin = .{}, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = width }, .max_size_content = .{ .w = if (width == 0) dvui.max_float_safe else width, .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}

// A row label or heading of the page: dvui's own label inset, so its text starts on the sheet
// title's column like every other page's ("every settings page's labels start on the sheet's
// text column").
fn rowLabel(src: std.builtin.SourceLocation, text: []const u8, width: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = width }, .max_size_content = .{ .w = if (width == 0) dvui.max_float_safe else width, .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}
