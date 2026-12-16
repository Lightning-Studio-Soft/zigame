//! **Settings → General → Snapping…** — the gizmo's snapping steps
//! (`project.json` → `editor.snap`, docs/PROJECT_FORMAT.md → "`editor`"),
//! drafted and applied through the same `set_snap_settings` op `zigame snap`
//! and the agent use.
//!
//! A sub-page like Game → Project details: it keeps the sheet at six tabs,
//! holds an independent draft (nothing is written until Apply), explains an
//! invalid field in place and leaves the file alone, and Back returns to
//! General with the draft intact. Apply writes only what differs from the
//! engine's defaults — a field put back to its default is written as `null`,
//! which removes it — so the file lists exactly what the project changed.
const std = @import("std");

/// The modifier's name in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const host_look = @import("host_look.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const model = @import("../project/editor_settings.zig");
const Session = @import("../ops/ops.zig").Session;

pub const Outcome = enum { none, back, saved };

/// The tags a test clicks and types into.
pub const open_tag = "settings.snap.open";
pub const apply_tag = "snap.apply";
pub const reset_tag = "snap.reset";
pub const back_tag = "snap.back";
pub const problem_tag = "snap.problem";

/// One field of the page: which `Snap` field it drafts, what it is called on
/// screen and the upper bound its explanation quotes.
const Field = struct { name: []const u8, label: []const u8, tag: []const u8, unit: []const u8, maximum: f32 };
pub const fields = [_]Field{
    .{ .name = "grid", .label = "Grid (m)", .tag = "snap.grid", .unit = " m", .maximum = model.Snap.max_grid },
    .{ .name = "angle_degrees", .label = "Angle (°)", .tag = "snap.angle_degrees", .unit = "°", .maximum = model.Snap.max_angle_degrees },
    .{ .name = "scale_step", .label = "Scale step", .tag = "snap.scale_step", .unit = "", .maximum = model.Snap.max_scale_step },
};

pub const Page = struct {
    values: [fields.len][32]u8 = @splat(@splat(0)),
    problem: []const u8 = "",
    problem_buffer: [120]u8 = @splat(0),
    read_ok: bool = false,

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
        self.read_ok = true;
    }

    fn read(self: *Page, snap: model.Snap) void {
        self.problem = "";
        inline for (fields, 0..) |spec, index| {
            self.values[index] = @splat(0);
            _ = std.fmt.bufPrint(&self.values[index], "{d}", .{@field(snap, spec.name)}) catch "";
        }
    }

    /// The draft as a `set_snap_settings` patch, or null with `problem` set.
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
            if (index > 0) writer.writeByte(',') catch return null;
            // A default is written as null: the file then lists only what this
            // project changed, and a later engine default is followed.
            if (value == @field(defaults, spec.name)) {
                writer.print("\"{s}\":null", .{spec.name}) catch return null;
            } else {
                writer.print("\"{s}\":{d}", .{ spec.name, value }) catch return null;
            }
        }
        writer.writeByte('}') catch return null;
        return writer.buffered();
    }

    fn apply(self: *Page, session: *Session) bool {
        self.problem = "";
        var buffer: [256]u8 = undefined;
        const json = self.patch(&buffer) orelse return false;
        session.ops().setSnapSettings(json) catch {
            self.problem = "Snapping steps could not be saved.";
            return false;
        };
        return true;
    }

    pub fn draw(self: *Page, session: *Session, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "snap.viewport" });
            defer viewport.deinit();
            {
                // A row of a whole-pixel height, so every field row under it
                // starts on the physical grid at 175 % (`ui_lint` → snapped).
                var intro = row(@src(), fields.len, 28);
                defer intro.deinit();
                // dvui's own label inset, as every label on the sheet: the
                // text starts on the title's column.
                dvui.labelNoFmt(@src(), host_look.text("Hold {primary} while dragging a handle to snap to these steps."), .{}, .{
                    .gravity_y = 0.5,
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = chrome.onGlass(.weak) },
                });
            }
            inline for (fields, 0..) |spec, index| {
                var line = row(@src(), index, 40);
                defer line.deinit();
                label(@src(), spec.label);
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .tag = spec.tag });
                defer cell.deinit();
                _ = drawer.textFieldEx(@src(), 0xf00 + index, &self.values[index], .{ .fill_cell = true });
            }
        }
        {
            var status = row(@src(), 0, 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else "Saved in project.json; the handles use it at once.", .{}, .{
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else chrome.onGlass(.weak) },
                .tag = if (self.problem.len > 0) problem_tag else null,
            });
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
        defer buttons.deinit();
        if (ds.button(@src(), "Apply snapping").tag(apply_tag).disabled(!self.read_ok).variant(.filled).size(.sm).draw() and self.apply(session)) return .saved;
        ds.spacer(@src());
        if (ds.button(@src(), "Reset").tag(reset_tag).size(.sm).draw()) self.read(.{});
        if (ds.button(@src(), "Back").tag(back_tag).size(.sm).draw()) return .back;
        return .none;
    }
};

/// The one-line summary General shows beside the button: what a Ctrl-drag
/// snaps to right now, from the live manifest.
pub fn summary(buffer: []u8, snap: model.Snap) []const u8 {
    return std.fmt.bufPrint(buffer, "{d} m · {d}° · ×{d}", .{ snap.grid, snap.angle_degrees, snap.scale_step }) catch "";
}

fn row(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

// With dvui's label inset, so the text starts on the sheet title's column like every
// other page's ("every settings page's labels start on the sheet's text column").
fn label(src: std.builtin.SourceLocation, text: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = layout.snap(96) }, .max_size_content = .{ .w = layout.snap(96), .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}

test {
    _ = @import("snap_settings_tests.zig");
}
