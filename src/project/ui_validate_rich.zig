//! **What `zigame check` says of the marks in a rich text** (docs/UI.md -> "Rich
//! text"): a mark there is none of is drawn as it is written, and a picture, a style or
//! a colour that is not there is only missing on the glass.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const rich = @import("../ui/rich.zig");
const strings_mod = @import("../ui/strings.zig");
const theme_mod = @import("../ui/theme.zig");
const words = @import("../ui/words.zig");
const Judge = @import("ui_validate_rules.zig").Judge;

const Entity = sparse_set.Entity;
const Error = Judge.Error;

/// One line with marks in it, whoever shows it.
pub fn checkMarks(judge: *Judge, who: []const u8, written: []const u8, entity: Entity) Error!void {
    var faults: std.ArrayList(rich.Fault) = .empty;
    const line = try rich.read(judge.arena, strings_mod.spoken(judge.strings, written), &faults);
    for (faults.items) |fault| switch (fault) {
        .unknown => |mark| try judge.warn("{s} says [{s}], which is no mark, so it is shown as it is written: b, color, size, font, style, icon and link are ([[ writes one [)", .{ who, mark }),
        .value => |mark| try judge.warn("{s} says [{s}], and a size is a number of pixels, up to {d}", .{ who, mark, theme_mod.max_style_size }),
        .open => |mark| try judge.warn("{s} opens [{s}] and never closes it", .{ who, mark }),
        .stray => |mark| try judge.warn("{s} closes [/{s}], and nothing there is open", .{ who, mark }),
    };
    var asked: std.StringHashMapUnmanaged(void) = .empty;
    for (line.spans) |span| {
        if (span.icon.len != 0 and !(try asked.getOrPut(judge.arena, span.icon)).found_existing) {
            if (words.hasValues(span.icon)) {
                try judge.checkEach(who, .picture, span.icon, entity);
            } else if (!judge.project.exists(span.icon)) try judge.fail("{s} shows \"{s}\", which is not in the project", .{ who, span.icon });
        }
        const style = span.look.style;
        if (style.len != 0 and !(try asked.getOrPut(judge.arena, style)).found_existing) {
            if (words.hasValues(style)) {
                try judge.checkEach(who, .style, style, entity);
            } else if (judge.theme.style(style) == null) try judge.warn("{s} names style \"{s}\", and the theme has none called that (project.json theme.styles)", .{ who, style });
        }
        const color = span.look.color;
        if (color.len != 0 and !(try asked.getOrPut(judge.arena, color)).found_existing) {
            if (!words.hasValues(color) and !theme_mod.isColor(color)) try judge.warn("{s} asks for the colour \"{s}\", and there is none: text, accent, danger, muted, focus, surface, background or #rrggbb", .{ who, color });
        }
    }
}

test {
    _ = @import("ui_validate_rich_tests.zig");
}
