//! **What a tooltip gets wrong** (docs/UI.md -> "Tooltips"): one that never comes, or
//! asks for a row nobody has. `ui_validate_rules.zig` asks for every screen file.
//!
//! A panel that is a tooltip's template is about the row that is, so what is in it is
//! judged by the tooltips that show it and not by where it stands on the screen.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const layout = @import("../ui/layout.zig");
const tips = @import("../ui/tips.zig");
const words = @import("../ui/words.zig");
const rich_rules = @import("ui_validate_rich.zig");
const rules = @import("ui_validate_rules.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Known = rules.Known;
const Error = error{OutOfMemory};
const Tooltip = components.Tooltip;

/// What the lines of a tooltip may name besides what every line may.
pub const About = struct {
    row: ?*const Known = null,
    /// The row it is compared with, when it says there is one.
    other: ?*const Known = null,
    /// The links of its widget's words say what `{link}` is.
    has_links: bool = false,
};

/// Find the panels that are templates, before anything in them is judged.
pub fn collect(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(Tooltip)) |entity| {
        const tooltip = judge.screen.getComponent(entity, Tooltip).?;
        const who = judge.nameOf(entity, "a Tooltip");
        const about = try judge.arena.create(About);
        about.* = .{
            .row = judge.lists.getPtr(entity) orelse judge.rowAround(entity),
            .has_links = if (judge.screen.getComponent(entity, components.Text)) |text| text.rich else false,
        };
        try judge.tips.put(judge.arena, entity, about);
        if (tooltip.items_len != 0) {
            const known = try judge.arena.create(Known);
            known.* = try judge.readKnown(tooltip.getItems(), who);
            // What picks the row is asked of the one its widget is in.
            try judge.checkRowWanted(who, tooltip.getWhere(), about, known);
            about.row = known;
        } else if (tooltip.where_len != 0) {
            try judge.warn("{s} says where but not items: where picks a row of that table, and with none it is about the row its widget is in", .{who});
        }
        if (tooltip.compare_len != 0) {
            const known = try judge.arena.create(Known);
            known.* = try judge.readKnown(tooltip.getCompare(), who);
            try judge.checkRowWanted(who, tooltip.getCompareWhere(), about, known);
            about.other = known;
        } else if (tooltip.compare_where_len != 0 or tooltip.compare_title_len != 0) {
            try judge.warn("{s} says how to compare but not with what: compare is the table to look in", .{who});
        }
        if (tooltip.template_len == 0) continue;
        const template = tips.panelNamed(judge.screen, tooltip.getTemplate()) orelse {
            try judge.warn("{s} shows the panel \"{s}\", and no Panel on this screen is called that", .{ who, tooltip.getTemplate() });
            continue;
        };
        if (judge.screen.getComponent(template, components.Panel).?.visible) {
            try judge.warn("{s} is what {s} says of itself, and it is on the screen too: set its visible to false", .{ tooltip.getTemplate(), who });
        }
        // Shown by several, it is judged by the first.
        const found = try judge.templates.getOrPut(judge.arena, template);
        if (!found.found_existing) found.value_ptr.* = about;
    }
}

pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(Tooltip)) |entity| {
        const tooltip = judge.screen.getComponent(entity, Tooltip).?;
        const who = judge.nameOf(entity, "a Tooltip");
        const about = judge.tips.get(entity).?;
        if (tooltip.text_len == 0 and tooltip.template_len == 0) {
            try judge.warn("{s} has a Tooltip with nothing to say: give it text, or the name of a panel as its template", .{who});
        }
        if (tooltip.text_len != 0 and tooltip.template_len != 0) {
            try judge.warn("{s} has a Tooltip with text and a template: the panel is what it shows, and the text is never seen", .{who});
        }
        const outer = judge.about;
        judge.about = about;
        defer judge.about = outer;
        for ([_][]const u8{ tooltip.getText(), tooltip.getCompareTitle() }) |line| try judge.checkLine(who, line, about.row);
        try rich_rules.checkMarks(judge, who, tooltip.getText(), entity);
        // One it does not name is made of the theme's colours.
        const style = if (tooltip.style_len == 0) "" else tooltip.getStyle();
        if (words.hasValues(style)) {
            try judge.checkEach(who, .style, style, entity);
        } else if (style.len != 0 and judge.theme.style(style) == null) {
            try judge.warn("{s} has a Tooltip of style \"{s}\", which the theme does not have, so it takes none (project.json theme.styles)", .{ who, style });
        }
        if (!isPointedAt(judge)) {
            try judge.warn("{s} has a Tooltip that never comes: its screen takes no input (interactive is none and captures_input is off); interactive: pointer lets it be pointed at", .{who});
        }
        if (!isWidget(judge, entity)) try judge.warn("{s} has a Tooltip and is no widget, so nobody can point at it", .{who});
    }
}

/// Whether anything on the screen answers a pointer.
pub fn isPointedAt(judge: *const Judge) bool {
    for (judge.screen.entitiesWith(components.Screen)) |root| {
        const screen = judge.screen.getComponent(root, components.Screen).?;
        if (screen.interactive != .none or screen.captures_input) return true;
    }
    return judge.screen.entitiesWith(components.Screen).len == 0;
}

/// Whether it is drawn at all, and so can be pointed at.
pub fn isWidget(judge: *const Judge, entity: Entity) bool {
    const kind = layout.kindOf(judge.screen, entity) orelse return false;
    return kind != .screen;
}

/// `{other.damage}` and `{link}`, where a tooltip is about them. True when the name was
/// one of those.
pub fn checkName(judge: *Judge, who: []const u8, name: []const u8) Error!bool {
    const is_other = std.mem.startsWith(u8, name, "other.");
    const is_link = std.mem.eql(u8, name, words.link_name);
    if (!is_other and !is_link) return false;
    const about = judge.about orelse return false;
    if (is_link) {
        if (!about.has_links) try judge.warn("{s} shows {{link}}, and only the links of a Text that is rich have one", .{who});
        return true;
    }
    const other = about.other orelse {
        try judge.warn("{s} shows {{{s}}}, and its Tooltip compares with nothing: compare is the table to look in", .{ who, name });
        return true;
    };
    try judge.checkValue(who, name["other.".len..], other);
    return true;
}

test {
    _ = @import("ui_validate_tips_tests.zig");
}
