//! Settings → Audio: the session's mix (`settings_mix.zig`), and the project's
//! bus names and starting gains, drafted. Apply uses the shared operation.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const settings_mix = @import("settings_mix.zig");
const Setting = @import("settings_catalog.zig").Setting;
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
    /// The buses as they were read: Apply writes what is not so any more.
    original: [capacity]Name = @splat(@splat(0)),
    original_gains: [capacity][64]u8 = @splat(@splat(0)),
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
        self.original_gains = self.gains;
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
        // Nothing left behind, or a bus added and removed reads as a change.
        self.names[self.count] = @splat(0);
        self.gains[self.count] = @splat(0);
    }

    /// The gain a bus was read with; null for a bus the page did not have then.
    fn originalGain(self: *const Page, bus_name: []const u8) ?f32 {
        for (0..self.original_count) |index| {
            if (!std.mem.eql(u8, bus_name, std.mem.sliceTo(&self.original[index], 0))) continue;
            return std.fmt.parseFloat(f32, std.mem.sliceTo(&self.original_gains[index], 0)) catch null;
        }
        return null;
    }

    /// Save what was changed. True when there was something and the file has it.
    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        const something = self.save(session, allocator) catch |err| {
            self.problem = switch (err) {
                error.InvalidAudioSettings, error.InvalidCharacter, error.InvalidField => "Use unique bus names and gains of zero or more.",
                error.PlayInProgress => "Stop the preview before applying.",
                error.OutOfMemory => "Not enough memory to save settings.",
                else => "Audio settings could not be saved.",
            };
            return false;
        };
        self.show(session, allocator);
        return something;
    }

    fn save(self: *Page, session: *Session, allocator: std.mem.Allocator) !bool {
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
        while (entries.next()) |entry| {
            const was = self.originalGain(entry.key_ptr.*);
            if (was == null or was.? != entry.value_ptr.*) try values.put(scratch, entry.key_ptr.*, .{ .number_string = try std.fmt.allocPrint(scratch, "{d}", .{entry.value_ptr.*}) });
        }
        if (values.count() == 0) return false;
        var patch: std.json.ObjectMap = .empty;
        try patch.put(scratch, "buses", .{ .object = values });
        var writer: std.Io.Writer.Allocating = .init(scratch);
        try std.json.Stringify.value(std.json.Value{ .object = patch }, .{}, &writer.writer);
        try session.ops().setAudioSettings(writer.written());
        return true;
    }

    pub const Outcome = union(enum) {
        none,
        /// Apply saved the starting volumes and replaced the stopped preview's
        /// mixer.
        saved,
        /// A slider of the session's mix moved.
        moved: settings_mix.Moved,
    };

    /// The session's mix over the volumes the game starts with.
    pub fn draw(self: *Page, mix: *settings_mix.Mix, session: *Session, allocator: std.mem.Allocator, height: f32) Outcome {
        var outcome: Outcome = .none;
        {
            if (self.scroll_to_end > 0) {
                self.scroll_to_end -= 1;
                self.scroll.scrollToOffset(.vertical, self.scroll.scrollMax(.vertical));
            }
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "audio.viewport");
            defer body.end();
            if (mix.draw(session, allocator)) |moved| outcome = .{ .moved = moved };
            self.drawVolumes();
        }
        const footer = rows.footer(@src(), self.problem, "audio.problem");
        defer footer.end();
        if (rows.applyButton(@src(), "Apply", "audio.apply", true) and self.apply(session, allocator)) return .saved;
        return outcome;
    }

    fn drawVolumes(self: *Page) void {
        const theme = ds.tokens.current;
        const info = Setting.starting_volumes.info();
        var card = rows.card(@src(), 0, info.name);
        defer card.end();
        card.setting = .starting_volumes;
        card.note(@src(), 0, info.help, chrome.onGlass(.weak), null);
        const gap = layout.snap(theme.space_sm);
        const remove_width = layout.snap(layout.control_height);
        var removed: ?usize = null;
        for (0..self.count) |index| {
            const group = card.open(@src(), index);
            defer group.deinit();
            // A bus is its name, its volume and, when the project added it, a
            // remove button: the volumes share one column down the list.
            const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal });
            defer line.deinit();
            if (index < fixed_names.len) {
                const cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .tag = name_tags[index] });
                defer cell.deinit();
                dvui.labelNoFmt(@src(), self.name(index), .{}, .{ .padding = .{ .x = rows.text_inset }, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) } });
            } else _ = rows.fieldCell(@src(), 0x900 + index, name_tags[index], &self.names[index], .{ .placeholder = "Name", .fill = true });
            _ = rows.fieldCell(@src(), 0xa00 + index, gain_tags[index], &self.gains[index], .{ .width = 72 });
            if (index >= fixed_names.len) {
                if (ds.iconButton(@src(), "remove_bus", ds.icons.x).idExtra(index).tag(remove_tags[index]).size(.sm).variant(.ghost).gravityY(0.5).draw()) removed = index;
            } else _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = remove_width } });
        }
        {
            const group = card.open(@src(), capacity);
            defer group.deinit();
            if (ds.button(@src(), "Add bus").tag("audio.add").disabled(self.count == capacity).variant(.outlined).size(.sm).draw()) self.add();
        }
        if (removed) |index| self.remove(index);
    }
};
