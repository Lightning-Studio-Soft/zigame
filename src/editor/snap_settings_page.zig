//! **Settings → Snapping** — the gizmo's snapping steps
//! (`project.json` → `editor.snap`, docs/PROJECT_FORMAT.md → "`editor`"),
//! drafted and applied through the same `set_snap_settings` op `zigame snap`
//! and the agent use.
//!
//! It holds an independent draft (nothing is written until Apply), explains an
//! invalid field in place and leaves the file alone. Apply writes only what differs from the
//! engine's defaults — a field put back to its default is written as `null`,
//! which removes it — so the file lists exactly what the project changed.
const std = @import("std");

/// The modifier's name in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const host_look = @import("host_look.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const Setting = @import("settings_catalog.zig").Setting;
const model = @import("../project/editor_settings.zig");
const Session = @import("../ops/ops.zig").Session;

pub const Outcome = enum { none, saved };

/// The tags a test clicks and types into.
pub const open_tag = "settings.snap.open";
pub const apply_tag = "snap.apply";
pub const reset_tag = "snap.reset";
pub const problem_tag = "snap.problem";

/// One field of the page: which `Snap` field it drafts, what it is called on
/// screen and the upper bound its explanation quotes.
const Field = struct { name: []const u8, setting: Setting, label: []const u8, tag: []const u8, unit: []const u8, maximum: f32 };
pub const fields = [_]Field{
    .{ .name = "grid", .setting = .snap_grid, .label = "Grid (m)", .tag = "snap.grid", .unit = " m", .maximum = model.Snap.max_grid },
    .{ .name = "angle_degrees", .setting = .snap_angle, .label = "Angle (°)", .tag = "snap.angle_degrees", .unit = "°", .maximum = model.Snap.max_angle_degrees },
    .{ .name = "scale_step", .setting = .snap_scale, .label = "Scale step", .tag = "snap.scale_step", .unit = "", .maximum = model.Snap.max_scale_step },
};

pub const Page = struct {
    values: [fields.len][32]u8 = @splat(@splat(0)),
    /// The same as they were read: Apply writes what is not so any more.
    was: [fields.len][32]u8 = @splat(@splat(0)),
    problem: []const u8 = "",
    problem_buffer: [120]u8 = @splat(0),
    read_ok: bool = false,
    scroll: dvui.ScrollInfo = .{},

    /// Read the saved steps into an independent draft.
    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.read_ok = false;
        const json = session.ops().getSnapSettings(allocator) catch {
            self.problem = "Snapping steps could not be read.";
            return;
        };
        defer allocator.free(json);
        const parsed = std.json.parseFromSlice(model.Snap, allocator, json, .{}) catch {
            self.problem = "Snapping steps could not be read.";
            return;
        };
        defer parsed.deinit();
        self.read(parsed.value);
        self.was = self.values;
        self.read_ok = true;
    }

    fn read(self: *Page, snap: model.Snap) void {
        self.problem = "";
        inline for (fields, 0..) |spec, index| {
            self.values[index] = @splat(0);
            _ = std.fmt.bufPrint(&self.values[index], "{d}", .{@field(snap, spec.name)}) catch "";
        }
    }

    /// What was changed as a `set_snap_settings` patch (`{}` for nothing), or null
    /// with `problem` set.
    fn patch(self: *Page, buffer: []u8) ?[]const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        writer.writeByte('{') catch return null;
        const defaults: model.Snap = .{};
        inline for (fields, 0..) |spec, index| {
            const text = std.mem.trim(u8, std.mem.sliceTo(&self.values[index], 0), " \t");
            const value = std.fmt.parseFloat(f32, text) catch {
                self.problem = std.fmt.bufPrint(&self.problem_buffer, "{s}: enter a number.", .{spec.label}) catch "Enter a number.";
                return null;
            };
            if (!std.math.isFinite(value) or value <= 0 or value > spec.maximum) {
                self.problem = std.fmt.bufPrint(&self.problem_buffer, "{s}: use a number above 0, at most {d}{s}.", .{ spec.label, spec.maximum, spec.unit }) catch "Use a step above zero.";
                return null;
            }
            const was = std.fmt.parseFloat(f32, std.mem.sliceTo(&self.was[index], 0)) catch std.math.nan(f32);
            if (value != was) {
                if (writer.end > 1) writer.writeByte(',') catch return null;
                // A default is written as null: the file then lists only what this
                // project changed, and a later engine default is followed.
                if (value == @field(defaults, spec.name)) {
                    writer.print("\"{s}\":null", .{spec.name}) catch return null;
                } else {
                    writer.print("\"{s}\":{d}", .{ spec.name, value }) catch return null;
                }
            }
        }
        writer.writeByte('}') catch return null;
        return writer.buffered();
    }

    /// Save what was changed. True when there was something and the file has it.
    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.problem = "";
        var buffer: [256]u8 = undefined;
        const json = self.patch(&buffer) orelse return false;
        const something = json.len > "{}".len;
        if (something) session.ops().setSnapSettings(json) catch {
            self.problem = "Snapping steps could not be saved.";
            return false;
        };
        // The file may have moved on since the page was read.
        self.show(session, allocator);
        return something;
    }

    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) Outcome {
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "snap.viewport");
            defer body.end();
            var card = rows.card(@src(), 0, null);
            defer card.end();
            card.note(@src(), 0, host_look.text("Hold {primary} while dragging a handle to snap to these steps."), chrome.onGlass(.weak), null);
            inline for (fields, 0..) |spec, index| {
                var line = card.row(@src(), spec.setting, .{});
                defer line.end();
                _ = rows.fieldCell(@src(), 0xf00 + index, spec.tag, &self.values[index], .{ .width = rows.number_width });
            }
        }
        const footer = rows.footer(@src(), self.problem, problem_tag);
        defer footer.end();
        if (ds.button(@src(), "Reset").tag(reset_tag).variant(.ghost).size(.sm).draw()) self.read(.{});
        if (rows.applyButton(@src(), "Apply", apply_tag, self.read_ok) and self.apply(session, allocator)) return .saved;
        return .none;
    }
};

test {
    _ = @import("snap_settings_tests.zig");
}
