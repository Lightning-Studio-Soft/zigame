//! **Settings → Performance**: what the game should stay within (`project.json` →
//! `perf`, docs/PROJECT_FORMAT.md → "Performance budget"), and the way to what it
//! really takes: the Why page of the panel `F3` opens.
//!
//! Its rows are keys and nothing more, so `settings_keys.zig` does the work. A page
//! like it needs this file, its name in `settings_catalog.zig` and its place in
//! `settings_sheet.zig`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const settings_keys = @import("settings_keys.zig");
const Setting = @import("settings_catalog.zig").Setting;
const Session = @import("../ops/ops.zig").Session;

pub const Outcome = enum { none, saved, why_slow };

/// Opens the panel at what costs the most.
pub const why_tag = "performance.why";

const Keys = settings_keys.Keys(.perf, &.{ .frame_budget, .memory_budget, .effects_budget, .download_budget });

pub const Page = struct {
    keys: Keys = .{},
    scroll: dvui.ScrollInfo = .{},

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.keys.show(session, allocator);
    }

    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) Outcome {
        var outcome: Outcome = .none;
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "performance.viewport");
            defer body.end();
            {
                var card = rows.card(@src(), 0, null);
                defer card.end();
                self.frameTime(&card);
                _ = self.keys.row(@src(), &card, .memory_budget);
                _ = self.keys.row(@src(), &card, .effects_budget);
                _ = self.keys.row(@src(), &card, .download_budget);
            }
            var card = rows.card(@src(), 1, null);
            defer card.end();
            var line = card.row(@src(), .why_slow, .{});
            defer line.end();
            if (ds.button(@src(), "Show").tag(why_tag).variant(.outlined).size(.sm).draw()) outcome = .why_slow;
        }
        if (self.keys.footer(@src(), "performance", session, allocator)) return .saved;
        return outcome;
    }

    /// The time a picture may take, and how many of them that is in a second: a
    /// line of its own, so that another number under it moves nothing.
    fn frameTime(self: *Page, card: *rows.Card) void {
        const setting: Setting = .frame_budget;
        var buffer: [320]u8 = undefined;
        var options = comptime Keys.rowOptions(setting);
        // Under its words on a narrow page, where that line needs the width.
        options.control = .wide;
        options.help = perSecond(&buffer, self.keys.number(setting), setting.info().help);
        var line = card.row(@src(), setting, options);
        defer line.end();
        _ = self.keys.control(&line, setting, self.keys.text(setting));
    }
};

/// "60 pictures a second.", or what to type instead, and the row's help on the next
/// line. Either is one line on the narrowest page, or an empty field would move
/// the rows under it.
fn perSecond(buffer: []u8, milliseconds: ?f64, help: []const u8) []const u8 {
    const range = Setting.frame_budget.info().key.?.control.number;
    const time = milliseconds orelse return std.fmt.bufPrint(buffer, "Use {d} to {d}.\n{s}", .{ range.least, range.most, help }) catch help;
    const pictures = 1000 / time;
    // 16.6 ms is 60 pictures and a bit; six and a half say more than seven.
    const said = if (pictures < 10) @round(pictures * 10) / 10 else @round(pictures);
    return std.fmt.bufPrint(buffer, "{d} {s} a second.\n{s}", .{ said, if (said == 1) "picture" else "pictures", help }) catch help;
}

test "a time is said as pictures a second, whole ones from ten on" {
    const Case = struct { time: ?f64, says: []const u8 };
    var buffer: [80]u8 = undefined;
    for ([_]Case{
        .{ .time = 16.6, .says = "60 pictures a second.\nHelp." },
        .{ .time = 33.3, .says = "30 pictures a second.\nHelp." },
        .{ .time = 8.3, .says = "120 pictures a second.\nHelp." },
        .{ .time = 150, .says = "6.7 pictures a second.\nHelp." },
        .{ .time = 1000, .says = "1 picture a second.\nHelp." },
        .{ .time = null, .says = "Use 1 to 1000.\nHelp." },
    }) |case| try std.testing.expectEqualStrings(case.says, perSecond(&buffer, case.time, "Help."));
}
