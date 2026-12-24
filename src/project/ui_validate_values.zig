//! **What a widget that holds a value gets wrong** (docs/UI.md -> "Values"): a slider, a
//! tick box, tabs or a drop-down that changes nothing, or gives what nobody takes.
//! `ui_validate_rules.zig` asks for every screen file.
//!
//! Such a widget looks right and moves: that the game never hears of it is seen much
//! later. So a message says what it is bound to and what would be right there.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const component_meta = @import("../ecs/component_meta.zig");
const audio_buses = @import("../audio/buses.zig");
const components = @import("../components/mod.zig");
const rendering_settings = @import("rendering_settings.zig");
const setting_mod = @import("../components/setting.zig");
const bindings = @import("../ui/bindings.zig");
const data = @import("../ui/data.zig");
const languages = @import("../ui/languages.zig");
const values = @import("../ui/values.zig");
const words = @import("../ui/words.zig");
const rules = @import("ui_validate_rules.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const Slider = components.Slider;
const Toggle = components.Toggle;
const Tabs = components.Tabs;
const Dropdown = components.Dropdown;

/// What a widget puts where it is bound to.
const Gives = union(enum) {
    number,
    yes_no,
    /// One of these; null when a table says which.
    words: ?[]const []const u8,
};

pub fn check(judge: *Judge) Error!void {
    for (judge.screen.entitiesWith(Slider)) |entity| {
        const slider = judge.screen.getComponent(entity, Slider).?;
        const who = judge.nameOf(entity, "a Slider");
        try checkStyle(judge, who, slider.getStyle(), &.{ "knob", "filled" }, entity);
        try judge.checkLines(who, &.{slider.getColor()}, entity);
        if (slider.min == slider.max) try judge.warn("{s} has min == max, so its knob has nowhere to go", .{who});
        try checkBind(judge, who, slider.getBind(), .number, entity);
    }
    for (judge.screen.entitiesWith(Toggle)) |entity| {
        const toggle = judge.screen.getComponent(entity, Toggle).?;
        const who = judge.nameOf(entity, "a Toggle");
        try checkStyle(judge, who, toggle.getStyle(), &.{ "tick", "switch", "radio", "dot", "knob" }, entity);
        try judge.checkLines(who, &.{ toggle.getLabel(), toggle.getTextColor() }, entity);
        if (toggle.kind == .radio) try checkRadio(judge, who, entity, toggle);
        const stands_for = [1][]const u8{toggle.getValue()};
        try checkBind(judge, who, toggle.getBind(), if (toggle.kind == .radio) .{ .words = &stands_for } else .yes_no, entity);
    }
    for (judge.screen.entitiesWith(Tabs)) |entity| try checkTabs(judge, entity);
    for (judge.screen.entitiesWith(Dropdown)) |entity| try checkDropdown(judge, entity);
}

/// The names such a widget says of itself: `{Volume.value}`.
pub fn checkOwnNames(judge: *Judge, who: []const u8, name: []const u8, asked: []const u8, entity: Entity) Error!void {
    if (std.mem.eql(u8, asked, "value")) return;
    const is_toggle = judge.screen.hasComponent(entity, Toggle);
    const has_label = judge.screen.hasComponent(entity, Tabs) or judge.screen.hasComponent(entity, Dropdown);
    if (is_toggle and std.mem.eql(u8, asked, "on")) return;
    if (has_label and std.mem.eql(u8, asked, "label")) return;
    try judge.warn("{s} shows {{{s}}}, and that widget says {s}", .{ who, name, if (is_toggle) "value and on" else if (has_label) "value and label" else "value" });
}

/// Whether it is one of the four.
pub fn isHolder(judge: *const Judge, entity: Entity) bool {
    return values.Holder.of(judge.screen, entity) != null;
}

/// `{screen.page}`: some widget of the screen is bound to it.
pub fn checkShared(judge: *Judge, who: []const u8, name: []const u8) Error!void {
    if (values.isShared(judge.screen, name[values.shared_prefix.len..])) return;
    try judge.warn("{s} shows {{{s}}}, and no slider, tick box, tabs, drop-down or 3D model of this screen is bound to {s}", .{ who, name, name });
}

/// A style the theme has nothing of: neither itself nor one of its pieces
/// (`gold_knob`).
pub fn checkStyle(judge: *Judge, who: []const u8, style: []const u8, pieces: []const []const u8, entity: Entity) Error!void {
    if (style.len == 0) return;
    if (words.hasValues(style)) return judge.checkEach(who, .style, style, entity);
    if (judge.theme.style(style) != null) return;
    for (pieces) |piece| {
        if (judge.theme.style(try std.mem.concat(judge.arena, u8, &.{ style, "_", piece })) != null) return;
    }
    try judge.warn("{s} names style \"{s}\", and the theme has neither that nor \"{s}_{s}\", so it takes none (project.json theme.styles)", .{ who, style, style, pieces[0] });
}

// ─── What it is bound to ─────────────────────────────────────────────────────

pub fn checkBind(judge: *Judge, who: []const u8, bind: []const u8, gives: Gives, entity: Entity) Error!void {
    if (bind.len == 0) return;
    if (std.mem.indexOfAny(u8, bind, "{}") != null) {
        return judge.warn("{s} is bound to \"{s}\": bind is the name alone, {s}", .{ who, bind, std.mem.trim(u8, bind, "{} ") });
    }
    switch (values.Place.of(bind)) {
        .own, .shared => return,
        .row => {
            if (judge.rowAround(entity) == null) try judge.warn("{s} is bound to \"{s}\", and only what is under a List has an item", .{ who, bind });
            return;
        },
        .outside => {},
    }
    if (std.mem.startsWith(u8, bind, "setting.")) return checkOption(judge, who, bind, gives);
    if (bindings.isHostName(bind)) return judge.warn("{s} is bound to \"{s}\", which can be shown and not changed", .{ who, bind });
    const dot = std.mem.indexOfScalar(u8, bind, '.') orelse return checkVariable(judge, who, bind, gives);
    if (bindings.findByName(judge.screen, bind[0..dot])) |other| if (isHolder(judge, other)) {
        return judge.warn("{s} is bound to \"{s}\", which is another widget's own: bind both to one name of the screen, like screen.{s}", .{ who, bind, try lowered(judge, bind[0..dot]) });
    };
    try checkField(judge, who, bind, gives);
}

fn lowered(judge: *Judge, name: []const u8) Error![]const u8 {
    return std.ascii.allocLowerString(judge.arena, name);
}

fn checkOption(judge: *Judge, who: []const u8, bind: []const u8, gives: Gives) Error!void {
    if (std.mem.eql(u8, bind, bindings.still_name)) return;
    if (std.mem.eql(u8, bind, bindings.language_name)) return checkLanguage(judge, who, gives);
    const kind = setting_mod.kindOf(bind["setting.".len..]) orelse
        return judge.fail("{s} is bound to \"{s}\", and the player's options are setting.fullscreen, setting.render_scale, setting.frame_rate, setting.still, setting.language and setting.volume.<bus>", .{ who, bind });
    switch (kind) {
        .fullscreen, .render_scale => {},
        .frame_rate => try checkRates(judge, who, gives),
        .volume => |bus| {
            const buses = audio_buses.fromSettings(judge.project.manifest().audio orelse .{}) catch audio_buses.Table.init();
            if (buses.knows(bus)) return;
            try judge.fail("{s} changes the volume of \"{s}\", a bus this project does not have (master, sfx, music, ui, voice, or one in project.json audio.buses)", .{ who, bus });
        },
    }
}

/// A frame rate is one that can be held, and 0 is none.
fn checkRates(judge: *Judge, who: []const u8, gives: Gives) Error!void {
    if (gives != .words) return;
    const least = rendering_settings.Resolution.least_rate;
    const most = rendering_settings.Resolution.most_rate;
    for (gives.words orelse return) |value| {
        const rate = std.fmt.parseFloat(f32, value) catch -1;
        if (rate == 0 or (rate >= least and rate <= most)) continue;
        return judge.warn("{s} offers the frame rate \"{s}\": it is 0 for none, or {d} to {d}", .{ who, value, least, most });
    }
}

/// The language is chosen by its tag, and there has to be more than one.
fn checkLanguage(judge: *Judge, who: []const u8, gives: Gives) Error!void {
    const known = judge.languages orelse return;
    if (gives != .words) {
        return judge.warn("{s} is bound to \"" ++ bindings.language_name ++ "\", which is a language's tag: that is for a Dropdown with \"items\": \"" ++ languages.table_name ++ "\"", .{who});
    }
    if (known.count == 0) {
        return judge.warn("{s} is for choosing a language, and this game speaks one: another is a file beside strings.json, like strings.de.json", .{who});
    }
    for (gives.words orelse return) |tag| {
        // None at all is the one the player's machine asks for.
        if (tag.len == 0 or known.find(tag) != null) continue;
        try judge.warn("{s} offers the language \"{s}\", and there is no strings.{s}.json", .{ who, tag, tag });
    }
}

fn checkVariable(judge: *Judge, who: []const u8, name: []const u8, gives: Gives) Error!void {
    const table = components.variables_mod.tableConst(judge.game);
    const variable = (if (table) |found| found.get(name) else null) orelse {
        if (try judge.isSpokenOf(name)) return;
        return judge.warn("{s} is bound to \"{s}\", and no scene or script has a variable called that, so it changes nothing", .{ who, name });
    };
    switch (variable.kind) {
        .number => try checkNumbers(judge, who, name, gives),
        .flag => switch (gives) {
            .yes_no => {},
            .number => try judge.warn("{s} is bound to \"{s}\", which is yes or no, and a slider gives a number", .{ who, name }),
            .words => |all| for (all orelse return) |value| {
                if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")) continue;
                return judge.warn("{s} gives \"{s}\" to \"{s}\", which is true or false", .{ who, value, name });
            },
        },
        .text => if (gives == .number) try judge.warn("{s} is bound to \"{s}\", which is a text, and a slider gives a number", .{ who, name }),
    }
}

/// What a number takes: numbers.
fn checkNumbers(judge: *Judge, who: []const u8, name: []const u8, gives: Gives) Error!void {
    if (gives != .words) return;
    for (gives.words orelse return) |value| {
        if (data.numberIn(value) == null) return judge.warn("{s} gives \"{s}\" to \"{s}\", which is a number", .{ who, value, name });
    }
}

fn checkField(judge: *Judge, who: []const u8, name: []const u8, gives: Gives) Error!void {
    const slash = std.mem.indexOfScalar(u8, name, '/');
    if (slash) |at| if (bindings.findByName(judge.game, name[0..at]) == null) {
        try judge.warn("{s} is bound to \"{s}\", and nothing in the open scene is called \"{s}\"", .{ who, name, name[0..at] });
    };
    const rest = if (slash) |at| name[at + 1 ..] else name;
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse
        return judge.warn("{s} is bound to \"{s}\", which is no variable and no Component.field", .{ who, name });
    const meta = judge.registry.getMetaByName(rest[0..dot]) orelse
        return judge.warn("{s} is bound to \"{s}\", and there is no component called \"{s}\"", .{ who, name, rest[0..dot] });
    const field = meta.field(rest[dot + 1 ..]) orelse
        return judge.warn("{s} is bound to \"{s}\", and {s} has no field \"{s}\"", .{ who, name, meta.name, rest[dot + 1 ..] });
    switch (field.field_type) {
        .float, .int => if (gives == .yes_no)
            try judge.warn("{s} is bound to \"{s}\", which is a number, and a tick box gives true or false: a Dropdown or two radio buttons give the numbers", .{ who, name })
        else
            try checkNumbers(judge, who, name, gives),
        .bool => switch (gives) {
            .yes_no => {},
            .number => try judge.warn("{s} is bound to \"{s}\", which is yes or no, and a slider gives a number", .{ who, name }),
            .words => |all| for (all orelse return) |value| {
                if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")) continue;
                return judge.warn("{s} gives \"{s}\" to \"{s}\", which is true or false", .{ who, value, name });
            },
        },
        .string => if (gives == .number) try judge.warn("{s} is bound to \"{s}\", which is a text, and a slider gives a number", .{ who, name }),
        .enum_field => try checkVariants(judge, who, name, field, gives),
        else => try judge.warn("{s} is bound to \"{s}\", which is no number, no word and no yes or no", .{ who, name }),
    }
}

/// One of a few words: each that is given is one of them.
fn checkVariants(judge: *Judge, who: []const u8, name: []const u8, field: *const component_meta.FieldDescriptor, gives: Gives) Error!void {
    var known: std.ArrayList(u8) = .empty;
    for (field.enum_names, 0..) |candidate, index| try known.print(judge.arena, "{s}{s}", .{ if (index == 0) "" else ", ", candidate });
    if (gives != .words) return judge.warn("{s} is bound to \"{s}\", which is one of {s}: a Dropdown or radio buttons give those", .{ who, name, known.items });
    outer: for (gives.words orelse return) |value| {
        for (field.enum_names) |candidate| if (std.mem.eql(u8, candidate, value)) continue :outer;
        return judge.warn("{s} gives \"{s}\" to \"{s}\", which is one of {s}", .{ who, value, name, known.items });
    }
}

// ─── Radio buttons, tabs, a drop-down ────────────────────────────────────────

fn checkRadio(judge: *Judge, who: []const u8, entity: Entity, toggle: *const Toggle) Error!void {
    if (toggle.getValue().len == 0) return judge.warn("{s} is a radio button with no label and no value, so it stands for nothing and is never on", .{who});
    var together: usize = 0;
    var told = false;
    for (judge.screen.entitiesWith(Toggle)) |other| {
        const found = judge.screen.getComponent(other, Toggle).?;
        if (found.kind != .radio or !std.mem.eql(u8, found.getBind(), toggle.getBind())) continue;
        if (toggle.bind_len == 0 and judge.screen.getParent(other) != judge.screen.getParent(entity)) continue;
        together += 1;
        // Told once, by the later of the two.
        if (told or other >= entity or !std.mem.eql(u8, found.getValue(), toggle.getValue())) continue;
        told = true;
        try judge.warn("{s} stands for \"{s}\" and so does {s}, so both are on at once: give each a value of its own", .{ who, toggle.getValue(), judge.nameOf(other, "another radio button") });
    }
    if (together == 1 and judge.rowAround(entity) == null) {
        try judge.warn("{s} is a radio button alone, which nobody can turn off again: kind tick or switch is for yes and no (radio buttons go together by one bind, or by standing in one panel)", .{who});
    }
}

fn checkTabs(judge: *Judge, entity: Entity) Error!void {
    const tabs = judge.screen.getComponent(entity, Tabs).?;
    const who = judge.nameOf(entity, "a Tabs");
    try checkStyle(judge, who, tabs.getStyle(), &.{"tab"}, entity);
    const all = tabs.getTabs();
    if (all.len == 0) try judge.warn("{s} has no tabs, so nothing of it is seen: tabs takes rows of label and value", .{who});
    const given = try judge.arena.alloc([]const u8, all.len);
    for (all, given, 0..) |*tab, *value, index| {
        value.* = tab.getValue();
        try judge.checkLines(who, &.{tab.getLabel()}, entity);
        try judge.checkCondition(who, tab.getWhen(), judge.rowAround(entity), null);
        try judge.checkEach(who, .picture, tab.getIcon(), entity);
        if (tab.icon_len != 0 and !words.hasValues(tab.getIcon()) and !judge.project.exists(tab.getIcon())) {
            try judge.fail("{s} shows \"{s}\", which is not in the project", .{ who, tab.getIcon() });
        }
        if (value.len == 0) try judge.warn("tab {d} of {s} has no label and no value, so it stands for nothing", .{ index + 1, who });
    }
    try checkApart(judge, who, given);
    try checkBegins(judge, who, tabs.getValue(), given, "tabs");
    try checkBind(judge, who, tabs.getBind(), .{ .words = given }, entity);
}

fn checkDropdown(judge: *Judge, entity: Entity) Error!void {
    const dropdown = judge.screen.getComponent(entity, Dropdown).?;
    const who = judge.nameOf(entity, "a Dropdown");
    try checkStyle(judge, who, dropdown.getStyle(), &.{ "menu", "option" }, entity);
    try judge.checkLines(who, &.{dropdown.getPlaceholder()}, entity);
    const all = dropdown.getOptions();
    if (dropdown.items_len != 0) {
        if (all.len != 0) try judge.warn("{s} has items and options: the table is what it shows, and its options are never seen", .{who});
        const known = try judge.readKnown(dropdown.getItems(), who);
        for ([_][]const u8{ dropdown.getItemLabel(), dropdown.getItemValue() }) |line| try judge.checkLine(who, line, &known);
        return checkBind(judge, who, dropdown.getBind(), .{ .words = null }, entity);
    }
    if (all.len == 0) {
        if (std.mem.eql(u8, dropdown.getBind(), bindings.language_name)) {
            try judge.warn("{s} has nothing to choose from: \"items\": \"" ++ languages.table_name ++ "\" is the game's languages", .{who});
        } else {
            try judge.warn("{s} has nothing to choose from: give it options (rows of label and value), or items (a table)", .{who});
        }
    }
    const given = try judge.arena.alloc([]const u8, all.len);
    for (all, given) |*option, *value| {
        value.* = option.getValue();
        try judge.checkLines(who, &.{option.getLabel()}, entity);
    }
    try checkApart(judge, who, given);
    try checkBegins(judge, who, dropdown.getValue(), given, "options");
    try checkBind(judge, who, dropdown.getBind(), .{ .words = given }, entity);
}

/// Two that stand for one thing: choosing the second shows the first.
fn checkApart(judge: *Judge, who: []const u8, given: []const []const u8) Error!void {
    for (given, 0..) |value, index| {
        if (value.len == 0) continue;
        for (given[0..index]) |before| {
            if (!std.mem.eql(u8, before, value)) continue;
            return judge.warn("two of what {s} has to choose from stand for \"{s}\": give each a value of its own", .{ who, value });
        }
    }
}

fn checkBegins(judge: *Judge, who: []const u8, begins: []const u8, given: []const []const u8, what: []const u8) Error!void {
    if (begins.len == 0 or given.len == 0) return;
    for (given) |value| if (values.says(.{ .text = begins }, value)) return;
    try judge.warn("{s} begins with \"{s}\", which none of its {s} stands for", .{ who, begins, what });
}

test {
    _ = @import("ui_validate_values_tests.zig");
}
