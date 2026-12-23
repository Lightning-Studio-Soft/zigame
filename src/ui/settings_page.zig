//! **A `SettingsPage` as widgets, and what a press on it means**
//! (docs/CONTROLS.md -> "The controls page").
//!
//! Pure, like the slot picker (`save_slots.zig`): the host says how things are
//! (`Facts`) and this file makes the lines of the open page, puts the ones in
//! view into the widgets, and answers what a frame of input asks for
//! (`Action`). The host changes the player's settings
//! (`ops/settings_page_ops.zig`); this file changes only the page.
//!
//! The list is a window over its lines: a page has as many row widgets as it
//! shows, made once, and moving the list only changes what they say. So a game
//! with sixty controls has the same screen as one with six, and no widget is
//! ever outside its box.
const std = @import("std");
const Allocator = std.mem.Allocator;
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const page_mod = @import("../components/settings_page.zig");
const ui_common = @import("../components/ui_common.zig");
const action_map = @import("../runtime/action_map.zig");
const action_context = @import("../runtime/action_context.zig");
const button_names = @import("../runtime/button_names.zig");
const button_run = @import("button_run.zig");
const control_rows = @import("../runtime/control_rows.zig");
const one_hand = @import("../runtime/one_hand.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const layout_mod = @import("layout.zig");
const navigation = @import("navigation.zig");
const stack = @import("stack.zig");
const Theme = @import("theme.zig").Theme;

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const SettingsPage = page_mod.SettingsPage;
pub const Page = page_mod.Page;

const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const Device = player_settings.Device;
const Option = player_options.Option;
const Row = control_rows.Row;
const Way = control_rows.Way;

/// How a page is divided, in percent of its width.
const Shares = struct {
    /// How much of a row the name takes, and the inputs or the value.
    name: f32 = 42,
    value: f32 = 56,
    /// The help line, beside the two buttons that move the list.
    hint: f32 = 86,
    movers: f32 = 12.6,
    /// The size of its letters; 0 is the theme's.
    text: f32 = 0,
};
/// A page less than this wide, on a phone held upright, has smaller letters
/// and moves its list with buttons a finger can hit.
const narrow_width: f32 = 900;
const narrow: Shares = .{ .name = 48, .value = 50, .hint = 76, .movers = 22, .text = 20 };
/// One of the two inputs, in percent of what they share.
const input_share: f32 = 48.5;

/// One line of a page.
pub const Line = union(enum) {
    /// Whose settings these are, when several people play here.
    player,
    /// What the lines under it have in common.
    heading: []const u8,
    /// A control and its two inputs: an index into `Facts.rows`.
    control: u16,
    /// Whether a control is held or pressed once: an index into `Facts.rows`.
    once: u16,
    option: Option,

    /// Whether the focus can be on it.
    fn takesFocus(self: Line) bool {
        return self != .heading;
    }
};

/// What the page is in the middle of.
pub const Talk = union(enum) {
    none,
    /// The next key or button goes into `slot` of the control on `line`.
    listening: struct { line: u16, slot: u8, seconds: u8 },
    /// Another control has the input the player pressed.
    asking: struct { line: u16, slot: u8, input: Binding, owner: []const u8, can_swap: bool },
};

/// How things are, as the host sees them this frame.
pub const Facts = struct {
    /// The project's own map and this player's.
    map: *const ActionMap,
    theirs: *const ActionMap,
    /// With one hand (`runtime/one_hand.zig`): where everything is on its side
    /// of the controller, and the map with the keys near it.
    hand: ?*const one_hand.Plan = null,
    near: ?*const ActionMap = null,
    /// `control_rows.build` of the project's map.
    rows: []const Row,
    settings: *const player_settings.Player,
    /// The options that are one for everybody at the machine.
    machine: *const player_options.Values,
    words: player_options.Words = .{},
    theme: *const Theme = &.{},
    /// How many people play at this machine, and whose settings these are.
    players: u8 = 1,
    who: u8 = 1,
    /// What the player's controller has printed on it.
    pad: button_names.Family = .xbox,
    /// Whether the player's last input came from a controller: the help says
    /// its buttons.
    on_pad: bool = false,
    /// Whether anybody can touch this screen.
    touch: bool = false,
    /// Whether anything in the game is said in words.
    subtitled: bool = true,
    talk: Talk = .none,
    /// What just happened, until the focus moves: why an input cannot be had,
    /// what a control lost.
    notice: []const u8 = "",
};

/// What a frame of input asks for.
pub const Action = union(enum) {
    /// Another page, that many tabs to the right.
    turn: i8,
    open: Page,
    /// The next player's settings.
    player: i8,
    /// Wait for an input for this slot of the control on this line.
    listen: Place,
    /// Nothing on it.
    clear: Place,
    /// An option one step up or down.
    step: struct { option: Option, direction: i8 },
    /// An option at this share of its range, where the pointer is.
    set: struct { option: Option, share: f32 },
    /// Held, or pressed once: an index into `Facts.rows`.
    once: u16,
    /// The page as the game has it.
    reset,
    back,
    /// What becomes of whoever has the input; null is nothing after all.
    answer: ?Way,

    pub const Place = struct { row: u16, slot: u8 };
};

/// What the host reads beside the six directions of a menu.
pub const Extra = struct {
    /// The shoulder buttons, Page Up and Page Down: that many tabs along.
    turn: i8 = 0,
    /// Delete, or a controller's button on the left.
    clear: bool = false,
    /// The wheel: how many lines the list moves.
    scroll: i8 = 0,
};

// ─── The lines of a page ───────────────────────────────────────────────────

/// Which device a page's controls are on, or null.
pub fn deviceOf(page: Page) ?Device {
    return switch (page) {
        .keyboard => .keyboard,
        .controller => .pad,
        else => null,
    };
}

/// The options of a page, or null for a page of controls alone.
pub fn groupOf(page: Page) ?player_options.Group {
    return switch (page) {
        .keyboard => null,
        .controller => .controller,
        .looking => .looking,
        .touch => .touch,
        .timing => .timing,
        .seeing => .seeing,
        .hearing => .hearing,
    };
}

/// Whether a page has anything to change here: the glass is touched, and
/// something in the game hears of its options.
fn isOfUse(page: Page, facts: *const Facts) bool {
    if (page == .touch) return facts.touch;
    if (deviceOf(page) != null) return true;
    const group = groupOf(page) orelse return true;
    for (&player_options.table) |*info| {
        if (info.group == group and hearsOf(facts, info.option)) return true;
    }
    return false;
}

/// Whether anything in this game hears of an option.
fn hearsOf(facts: *const Facts, option: Option) bool {
    if (!facts.subtitled and std.mem.startsWith(u8, option.info().name, "subtitles")) return false;
    return player_settings.ofUse(facts.map, option);
}

/// The pages a widget has here: those it lists that this game and this machine
/// have a use for.
pub fn pagesOf(widget: *const SettingsPage, facts: *const Facts, buffer: *[page_mod.page_count]Page) []const Page {
    var listed: [page_mod.page_count]Page = undefined;
    var count: usize = 0;
    for (widget.listed(&listed)) |page| {
        if (!isOfUse(page, facts)) continue;
        buffer[count] = page;
        count += 1;
    }
    if (count == 0) {
        buffer[0] = listed[0];
        count = 1;
    }
    return buffer[0..count];
}

/// **Every line of the open page**, in `arena`.
pub fn linesOf(arena: Allocator, widget: *const SettingsPage, facts: *const Facts) error{OutOfMemory}![]Line {
    var lines: std.ArrayList(Line) = .empty;
    const page = widget.page;
    const group = groupOf(page);
    if (widget.player == 0 and facts.players > 1 and isEachPlayers(page)) try lines.append(arena, .player);
    if (deviceOf(page) != null) try controlLines(arena, facts, &lines);
    if (group) |own| {
        if (page == .controller and lines.items.len != 0) try lines.append(arena, .{ .heading = facts.words.say("settings.the_controller", "The controller itself") });
        for (&player_options.table) |*info| {
            if (info.group == own and hearsOf(facts, info.option)) try lines.append(arena, .{ .option = info.option });
        }
    }
    if (page == .timing) {
        var first = true;
        for (facts.rows, 0..) |*row, index| {
            if (!staysHeld(facts, row)) continue;
            if (first) try lines.append(arena, .{ .heading = facts.words.say("settings.held", "Held, or pressed once") });
            first = false;
            try lines.append(arena, .{ .once = @intCast(index) });
        }
    }
    return lines.toOwnedSlice(arena);
}

/// Whether a page's lines are each player's own; the picture, the sound and
/// the clock are one for everybody.
fn isEachPlayers(page: Page) bool {
    return switch (page) {
        .seeing, .hearing => false,
        else => true,
    };
}

/// The controls, those of one context together under its name.
fn controlLines(arena: Allocator, facts: *const Facts, lines: *std.ArrayList(Line)) error{OutOfMemory}!void {
    const contexts = facts.map.contexts.slice();
    if (contexts.len == 0) {
        for (0..facts.rows.len) |index| try lines.append(arena, .{ .control = @intCast(index) });
        return;
    }
    // A control of two contexts is listed with the first; one of none is
    // always there.
    for (0..contexts.len + 1) |place| {
        var first = true;
        for (facts.rows, 0..) |*row, index| {
            const set = facts.map.slice()[row.ends[0].action].contexts;
            const home: usize = if (set == 0) 0 else 1 + @as(usize, @ctz(set));
            if (home != place) continue;
            if (first) try lines.append(arena, .{ .heading = if (place == 0)
                facts.words.say("settings.always", "Always")
            else
                try contextName(arena, contexts[place - 1].name.slice(), facts.words) });
            first = false;
            try lines.append(arena, .{ .control = @intCast(index) });
        }
    }
}

/// `on_foot` as "On foot", unless the game's strings have `contexts.on_foot`.
fn contextName(arena: Allocator, name: []const u8, words: player_options.Words) error{OutOfMemory}![]const u8 {
    const said = words.sayOf("contexts.", name, "", "");
    if (said.len != 0) return said;
    const spoken = try arena.dupe(u8, name);
    for (spoken, 0..) |*byte, index| {
        if (byte.* == '_' or byte.* == '-') byte.* = ' ';
        if (index == 0) byte.* = std.ascii.toUpper(byte.*);
    }
    return spoken;
}

fn staysHeld(facts: *const Facts, row: *const Row) bool {
    for (row.slice()) |end| {
        const action = &facts.map.slice()[end.action];
        if (action.kind == .digital and player_settings.isHeld(action)) return true;
    }
    return false;
}

/// Whether the player presses a control once instead of holding it.
pub fn isOnce(facts: *const Facts, row: *const Row) bool {
    for (row.slice()) |end| {
        const action = &facts.theirs.slice()[end.action];
        if (action.toggled) return true;
    }
    return false;
}

/// An option's value: the machine's own, or this player's.
pub fn valueOf(facts: *const Facts, option: Option) f32 {
    const values = if (option.info().scope == .machine) facts.machine else &facts.settings.options;
    return values.get(option);
}

/// Where a value is in its range, 0 to 1.
fn shareOf(option: Option, value: f32) f32 {
    return switch (option.info().kind) {
        .number => |number| if (number.max > number.min) (value - number.min) / (number.max - number.min) else 0,
        else => 0,
    };
}

/// The value at a share of the range, on one of its steps.
pub fn valueAt(option: Option, share: f32) f32 {
    const number = switch (option.info().kind) {
        .number => |number| number,
        else => return valueStepped(option, 0, 0),
    };
    const wanted = number.min + (number.max - number.min) * std.math.clamp(share, 0, 1);
    return player_options.held(option, @round(wanted / number.step) * number.step);
}

/// The value one step along: a switch flips, a choice goes round, a number
/// stops at its ends.
pub fn valueStepped(option: Option, value: f32, direction: i8) f32 {
    const way: f32 = @floatFromInt(direction);
    return switch (option.info().kind) {
        .toggle => if (value != 0) 0 else 1,
        .choice => |choices| @floatFromInt(@mod(@as(i32, @intCast(player_options.placeOf(value, choices.len))) + direction, @as(i32, @intCast(choices.len)))),
        .number => |number| player_options.held(option, @round(value / number.step + way) * number.step),
    };
}

// ─── Making the widgets ────────────────────────────────────────────────────

/// Whether any `SettingsPage` in `world` still has to be made into widgets.
pub fn needsBuild(world: *const World) bool {
    for (world.entitiesWith(SettingsPage)) |entity| {
        const widget = world.getComponent(entity, SettingsPage) orelse continue;
        if (!widget.expanded) return true;
    }
    return false;
}

/// The page of a screen, or null: the first made, when there are two.
pub fn find(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(SettingsPage)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// Makes widgets under one another, each named after the page.
const Maker = struct {
    world: *World,
    owner: []const u8,

    fn add(self: Maker, parent: Entity, comptime tail: []const u8, args: anytype, comptime Component: type, value: Component) !Entity {
        var buffer: [world_mod.Name.max_len + 1]u8 = undefined;
        const entity = try self.world.createEntity();
        const name = std.fmt.bufPrint(&buffer, "{s}." ++ tail, .{self.owner} ++ args) catch self.owner;
        try self.world.setName(entity, name);
        try self.world.setParent(entity, parent);
        try self.world.setComponent(entity, Component, value);
        return entity;
    }
};

/// **Make every page of a shown screen into its widgets.** Once per shown
/// screen; `fill` says what they show.
pub fn build(world: *World) !void {
    while (needsBuild(world)) {
        const entity = for (world.entitiesWith(SettingsPage)) |candidate| {
            const widget = world.getComponent(candidate, SettingsPage) orelse continue;
            if (!widget.expanded) break candidate;
        } else return;
        try buildOne(world, entity);
    }
}

fn buildOne(world: *World, entity: Entity) !void {
    const shape = world.getComponent(entity, SettingsPage).?.*;
    const shares = sharesOf(&shape);
    // A copy: the world's own names move as the widgets get theirs.
    const owner: world_mod.Name = .init(world.getName(entity) orelse "Settings");
    const maker: Maker = .{ .world = world, .owner = owner.slice() };
    var made: page_mod.Widgets = .{};

    const tabs = try maker.add(entity, "tabs", .{}, components.Panel, box(.{ .layout = .row, .gap = tab_gap }));
    for (std.enums.values(Page)) |page| {
        var tab: components.Button = .{ .size = .{ tabWidth(widthOf(&shape), page_mod.page_count), 100, 0, 0 }, .width_mode = .percent, .height_mode = .percent };
        tab.visible = false;
        made.tabs[@backingInt(page)] = try maker.add(tabs, "tab.{s}", .{@tagName(page)}, components.Button, tab);
    }

    for (made.rows[0..shape.made()], 1..) |*row, number| {
        row.panel = try maker.add(entity, "row{d}", .{number}, components.Panel, box(.{}));
        row.heading = try maker.add(row.panel, "row{d}.heading", .{number}, components.Text, textBox(.left, 100, "heading"));
        row.name = try maker.add(row.panel, "row{d}.name", .{number}, components.Text, textBox(.left, shares.name, ""));
        const cells = try maker.add(row.panel, "row{d}.cells", .{number}, components.Panel, box(.{ .anchor = .right, .pivot = .right, .size = .{ shares.value, 100, 0, 0 } }));
        row.first = try maker.add(cells, "row{d}.first", .{number}, components.Button, cell(.left, input_share));
        row.second = try maker.add(cells, "row{d}.second", .{number}, components.Button, cell(.right, input_share));
        // A HUD bar's defaults, a nudge inside the safe area, would put it
        // beside its button instead of under it.
        row.bar = try maker.add(cells, "row{d}.bar", .{number}, components.Bar, .{
            .anchor = .left,
            .pivot = .left,
            .offset = .{ 0, 0, 0, 0 },
            .safe_area = false,
            .size = .{ 100, 100, 0, 0 },
            .width_mode = .percent,
            .height_mode = .percent,
            .max = 1,
        });
        row.value = try maker.add(cells, "row{d}.value", .{number}, components.Button, cell(.left, 100));
        if (number > shape.inView()) show(world, row.panel, false);
    }

    const foot = try maker.add(entity, "foot", .{}, components.Panel, box(.{}));
    var hint = textBox(.left, shares.hint, "hint");
    hint.wrap = true;
    made.hint = try maker.add(foot, "hint", .{}, components.Text, hint);
    const movers = try maker.add(foot, "movers", .{}, components.Panel, box(.{ .anchor = .right, .pivot = .right, .size = .{ shares.movers, 100, 0, 0 } }));
    made.up = try maker.add(movers, "up", .{}, components.Button, cell(.left, 48));
    made.down = try maker.add(movers, "down", .{}, components.Button, cell(.right, 48));

    const answers = try maker.add(entity, "answers", .{}, components.Panel, box(.{ .layout = .row, .gap = answer_gap }));
    for (&made.answers, 1..) |*answer, number| {
        answer.* = try maker.add(answers, "answer{d}", .{number}, components.Button, .{ .size = .{ answer_share, 100, 0, 0 }, .width_mode = .percent, .height_mode = .percent });
    }

    const widget = world.getComponentMut(entity, SettingsPage).?;
    widget.widgets = made;
    widget.expanded = true;
}

const tab_gap: f32 = 8;
const answer_gap: f32 = 16;
/// A button at the bottom, in percent: a fourth of the page and no less than
/// `answer_width`, as far as they all fit.
const answer_share: f32 = 23;
const answer_width: f32 = 300;

/// How wide the page is, in pixels at 1080p (of the whole screen when it is a
/// share of its parent, which is near enough for the gaps).
fn widthOf(widget: *const SettingsPage) f32 {
    return if (widget.width_mode == .pixels) widget.size[0] else 19.2 * widget.size[0];
}

fn sharesOf(widget: *const SettingsPage) Shares {
    return if (isNarrow(widthOf(widget))) narrow else .{};
}

/// Whether a page this wide has the smaller letters of a narrow one.
pub fn isNarrow(width: f32) bool {
    return width > 0 and width < narrow_width;
}

/// The width in percent of one of `count` things that fill a page `width` wide
/// with `gap` between them.
fn shareEach(width: f32, count: usize, gap: f32) f32 {
    const number: f32 = @floatFromInt(@max(count, 1));
    if (!(width > 0)) return 100 / number;
    return @max((width - gap * (number - 1)) / width * 100 / number, 1);
}

fn tabWidth(width: f32, count: usize) f32 {
    return shareEach(width, count, tab_gap);
}

/// A letter of the widest of our fonts and one that is as wide as it is high,
/// and how far one line is from the next, in the letters' own size: nothing
/// here has a font to measure with.
const letter_width: f32 = 0.6;
const full_width: f32 = 1;
const line_pitch: f32 = 1.3;
/// Nobody reads smaller ones.
const smallest_letters: f32 = 12;

/// How many lines `words` make in a box that is `wide` times as wide as a
/// letter is high, broken between words.
fn linesIn(words: []const u8, wide: f32) f32 {
    const Lines = struct {
        wide: f32,
        count: f32 = 1,
        used: f32 = 0,

        fn put(self: *@This(), word: f32) void {
            if (self.used > 0 and self.used + word > self.wide) {
                self.count += 1;
                self.used = 0;
            }
            self.used += word;
            const over = @floor(self.used / self.wide);
            self.count += over;
            self.used -= over * self.wide;
        }
    };
    var lines: Lines = .{ .wide = @max(wide, 1) };
    var word: f32 = 0;
    var runs = button_run.iterate(words);
    while (runs.next()) |run| switch (run) {
        .picture => |picture| word += picture.width(letter_width),
        .words => |text| for (text) |byte| {
            if (byte == ' ') {
                lines.put(word);
                lines.used += letter_width;
                word = 0;
            } else if (byte >= 0xE0) {
                word += full_width;
            } else if (byte & 0xC0 != 0x80) {
                word += letter_width;
            }
        },
    };
    lines.put(word);
    return lines.count;
}

/// The help line in the largest letters that show all of it: it is as long as a
/// language makes it, and its row is no higher than the others.
fn fitHint(world: *World, widget: *const SettingsPage, share: f32, own: f32, theme: *const Theme) void {
    const text = world.getComponentMut(widget.widgets.hint, components.Text) orelse return;
    const most = theme.textSizeOf(if (own > 0) own else if (theme.style("hint")) |look| look.size else 0);
    const wide = widthOf(widget) * share / 100;
    const tall = if (widget.row_height > 0) widget.row_height else theme.button_height;
    var letters = most;
    while (letters > smallest_letters and linesIn(text.getText(), wide / letters) * line_pitch * letters > tall) letters -= 1;
    text.size[0] = share;
    text.text_size = if (letters < most) letters else own;
}

/// **The widths that go by the page's own**: its tabs, the buttons at the
/// bottom and, on a narrow page, all of it. `fill` does it, and whoever
/// changes the page's width after.
pub fn fitWidths(world: *World, widget: *const SettingsPage, theme: *const Theme) void {
    const width = widthOf(widget);
    const shares = sharesOf(widget);
    const made = &widget.widgets;
    var tabs: usize = 0;
    for (made.tabs) |tab| tabs += @intFromBool(isShown(world, tab));
    for (made.tabs) |tab| size(world, tab, tabWidth(width, tabs), shares.text);
    var answers: usize = 0;
    for (made.answers) |answer| answers += @intFromBool(isShown(world, answer));
    const wanted = if (width > 0) @max(answer_share, answer_width / width * 100) else answer_share;
    for (made.answers) |answer| size(world, answer, @min(wanted, shareEach(width, answers, answer_gap)), shares.text);
    for (made.rows[0..widget.inView()]) |*row| {
        size(world, row.name, shares.name, shares.text);
        if (world.getParent(row.value)) |cells| size(world, cells, shares.value, 0);
        for ([_]Entity{ row.first, row.second }) |input_button| size(world, input_button, input_share, shares.text);
        size(world, row.value, 100, shares.text);
    }
    // The help line has all of its row while there is nothing to move.
    fitHint(world, widget, if (isShown(world, made.up)) shares.hint else 100, shares.text, theme);
    if (world.getParent(made.up)) |movers| size(world, movers, shares.movers, 0);
}

/// How many rows the page of a screen has in view, 0 when it has no page.
pub fn rowsInView(world: *const World) usize {
    const widget = world.getComponent(find(world) orelse return 0, SettingsPage) orelse return 0;
    return widget.inView();
}

/// **No more rows in view than the window has room for** (`count`): the list
/// moves instead. `fill` puts the line that has the focus among them.
pub fn fitRows(world: *World, widget: *SettingsPage, count: u8) void {
    if (widget.fits == count) return;
    widget.fits = count;
    for (widget.widgets.rows[0..widget.made()], 0..) |*row, place| show(world, row.panel, place < widget.inView());
}

/// A widget's width in percent, and the size of its letters.
fn size(world: *World, entity: Entity, share: f32, text_size: f32) void {
    if (world.getComponentMut(entity, components.Panel)) |panel| panel.size[0] = share;
    if (world.getComponentMut(entity, components.Text)) |text| {
        text.size[0] = share;
        text.text_size = text_size;
    }
    if (world.getComponentMut(entity, components.Button)) |button| {
        button.size[0] = share;
        button.text_size = text_size;
    }
}

/// A box that draws nothing.
fn box(shape: struct { anchor: ui_common.Anchor = .center, pivot: ui_common.Anchor = .center, size: @Vector(4, f32) = .{ 100, 100, 0, 0 }, layout: components.panel_mod.Layout = .absolute, gap: f32 = 0 }) components.Panel {
    var panel: components.Panel = .{ .padding = 0, .anchor = shape.anchor, .pivot = shape.pivot, .size = shape.size, .layout = shape.layout, .gap = shape.gap };
    panel.setColor("none");
    return panel;
}

fn textBox(anchor: ui_common.Anchor, share: f32, style: []const u8) components.Text {
    var text: components.Text = .{ .anchor = anchor, .pivot = anchor, .text_align = .left, .wrap = false, .size = .{ share, 100, 0, 0 }, .width_mode = .percent, .height_mode = .percent };
    ui_common.setString(&text.style, &text.style_len, style);
    return text;
}

fn cell(anchor: ui_common.Anchor, share: f32) components.Button {
    return .{ .anchor = anchor, .pivot = anchor, .size = .{ share, 100, 0, 0 }, .width_mode = .percent, .height_mode = .percent };
}

// ─── Filling them in ───────────────────────────────────────────────────────

/// **What the widgets show this frame**, and the focus put right: on the line
/// it was on, wherever that is now. The first time, on the first line.
pub fn fill(arena: Allocator, world: *World, entity: Entity, facts: *const Facts, focus: *Entity) error{OutOfMemory}!void {
    const widget = world.getComponentMut(entity, SettingsPage) orelse return;
    if (!widget.expanded) return;
    var buffer: [page_mod.page_count]Page = undefined;
    const pages = pagesOf(widget, facts, &buffer);
    const first_time = widget.who == 0;
    if (std.mem.indexOfScalar(Page, pages, widget.page) == null or first_time) widget.page = pages[0];
    widget.who = facts.who;

    const lines = try linesOf(arena, widget, facts);
    if (!widget.refocus) follow(widget, focus.*);
    if (first_time) widget.line = firstLine(lines) orelse 0;
    keepInView(widget, lines);

    const free = facts.talk == .none;
    for (std.enums.values(Page)) |page| {
        const tab = widget.widgets.tabs[@backingInt(page)];
        const listed = std.mem.indexOfScalar(Page, pages, page) != null;
        show(world, tab, listed);
        if (!listed) continue;
        say(world, tab, titleOf(page, facts.words));
        const current = page == widget.page;
        paint(world, tab, if (current) "accent" else "", if (current) "background" else "muted");
        reach(world, tab, free);
    }
    for (widget.widgets.rows[0..widget.inView()], 0..) |*row, place| {
        const index = widget.top + place;
        try fillRow(arena, world, widget, row, if (index < lines.len) lines[index] else null, @intCast(index), facts);
    }
    const room = widget.inView();
    const moves = lines.len > room;
    show(world, widget.widgets.up, moves);
    show(world, widget.widgets.down, moves);
    enable(world, widget.widgets.up, widget.top > 0);
    enable(world, widget.widgets.down, widget.top + room < lines.len);
    reach(world, widget.widgets.up, free);
    reach(world, widget.widgets.down, free);
    say(world, widget.widgets.up, "▲");
    say(world, widget.widgets.down, "▼");
    try fillHint(arena, world, widget, lines, facts);
    fillAnswers(world, widget, facts);
    fitWidths(world, widget, facts.theme);
    settle(world, widget, lines, facts, focus);
}

fn fillRow(arena: Allocator, world: *World, widget: *const SettingsPage, row: *const page_mod.RowWidgets, line: ?Line, index: u16, facts: *const Facts) error{OutOfMemory}!void {
    const what = line orelse {
        for ([_]Entity{ row.heading, row.name, row.first, row.second, row.bar, row.value }) |part| show(world, part, false);
        return light(world, row.name, false);
    };
    const inputs = what == .control;
    const valued = what == .option or what == .player or what == .once;
    const slides = what == .option and what.option.info().kind == .number;
    show(world, row.heading, what == .heading);
    show(world, row.name, what != .heading);
    show(world, row.first, inputs);
    show(world, row.second, inputs);
    show(world, row.bar, slides);
    show(world, row.value, valued);
    light(world, row.name, what != .heading and widget.line == index);
    const free = facts.talk == .none;
    reach(world, row.first, free);
    reach(world, row.second, free);
    reach(world, row.value, free);
    switch (what) {
        .heading => |text| say(world, row.heading, text),
        .player => {
            say(world, row.name, facts.words.say("settings.whose", "Whose settings"));
            say(world, row.value, try std.fmt.allocPrint(arena, "{s} {d}", .{ facts.words.say("settings.player", "Player"), widget.who }));
            paint(world, row.value, "", "");
        },
        .control => |at| {
            var label: [96]u8 = undefined;
            const control = &facts.rows[at];
            const device = deviceOf(widget.page) orelse .keyboard;
            try nameRow(arena, world, row, control_rows.labelOf(facts.map, control, facts.words, &label), control_rows.isChanged(facts.map, facts.settings, control, device));
            for ([_]Entity{ row.first, row.second }, 0..) |button, slot| {
                const waits = facts.talk == .listening and facts.talk.listening.line == index and facts.talk.listening.slot == slot;
                if (waits) {
                    // Too long for a narrow page, where the line below says it.
                    say(world, button, if (sharesOf(widget).text != 0) "…" else pressWhat(device, facts.words));
                    paint(world, button, "accent", "background");
                    // The focus stays on it: one that is nowhere is given to
                    // the screen's first button.
                    reach(world, button, true);
                    continue;
                }
                const asked = facts.talk == .asking and facts.talk.asking.line == index and facts.talk.asking.slot == slot;
                const own = if (asked) facts.talk.asking.input else inputAt(facts, control, device, slot) orelse stickAt(facts, control, device, slot) orelse {
                    say(world, button, "—");
                    paint(world, button, "", "muted");
                    continue;
                };
                say(world, button, try pictured(arena, facts, &own, device));
                const taken = asked or control_rows.clashOf(facts.map, facts.theirs, facts.rows, at, device, &own) != null;
                paint(world, button, "", if (taken) "danger" else "");
            }
        },
        .once => |at| {
            var label: [96]u8 = undefined;
            try nameRow(arena, world, row, control_rows.labelOf(facts.map, &facts.rows[at], facts.words, &label), false);
            say(world, row.value, if (isOnce(facts, &facts.rows[at])) facts.words.say("settings.once", "Pressed once") else facts.words.say("settings.hold", "Held"));
            paint(world, row.value, "", "");
        },
        .option => |option| {
            const value = valueOf(facts, option);
            try nameRow(arena, world, row, player_options.labelOf(option, facts.words), value != option.info().default);
            var said: [64]u8 = undefined;
            say(world, row.value, player_options.sayValue(option, value, facts.words, &said));
            // Over a bar the button is only its words and the focus ring.
            paint(world, row.value, if (slides) "none" else "", "");
            if (world.getComponentMut(row.bar, components.Bar)) |bar| bar.value = shareOf(option, value);
        },
    }
}

/// A row's name, with a dot behind it when the player changed what it says:
/// no colour, which not everybody sees and not every theme has room for.
fn nameRow(arena: Allocator, world: *World, row: *const page_mod.RowWidgets, name: []const u8, changed: bool) error{OutOfMemory}!void {
    say(world, row.name, if (changed) try std.fmt.allocPrint(arena, "{s} •", .{name}) else name);
}

/// The input in one of a control's places. The key a player with one hand was
/// given stands in the last: it is nobody's choice, so a new one goes over it.
fn inputAt(facts: *const Facts, control: *const Row, device: Device, slot: usize) ?Binding {
    const held = control_rows.inputs(facts.theirs, control, device);
    if (device == .keyboard and slot == control_rows.slots - 1) if (facts.near) |map| {
        const keys = control_rows.inputs(map, control, device);
        if (keys.count > 0 and !held.has(&keys.items[0])) return keys.items[0];
    };
    return if (slot < held.count) held.items[slot] else null;
}

/// The stick that moves the axis a row is an end of, pushed that way, in the
/// place after what the player chose: it is always there beside that, and none
/// of the inputs they can change. Not where one hand has the cross's arrows on
/// that stick already.
fn stickAt(facts: *const Facts, control: *const Row, device: Device, slot: usize) ?Binding {
    const held = control_rows.inputs(facts.theirs, control, device);
    if (device != .pad or slot != held.count) return null;
    for (control.slice()) |end| {
        const action = &facts.theirs.slice()[end.action];
        if (action.kind != .axis) continue;
        for (action.slice()) |*binding| {
            if (binding.source != .axis or !player_settings.isStick(binding.main())) continue;
            var pushed = binding.*;
            if (end.negative) pushed.sign = -pushed.sign;
            if (facts.hand) |plan| for (held.slice()) |*own| {
                if (player_settings.sameInput(&plan.imageOf(own).binding, &plan.imageOf(&pushed).binding)) return null;
            };
            return pushed;
        }
    }
    return null;
}

/// What a hand presses for `binding`, drawn (`button_run.zig`): with one hand,
/// where it is on its side, after a tap of the stick when it is in the other
/// half.
fn pictured(arena: Allocator, facts: *const Facts, binding: *const Binding, device: Device) error{OutOfMemory}![]const u8 {
    var line: std.Io.Writer.Allocating = .init(arena);
    const family: button_names.Family = if (device == .pad) facts.pad else .keyboard;
    var here: one_hand.Plan.Image = .{ .binding = binding.* };
    if (device == .pad) if (facts.hand) |plan| {
        here = plan.imageOf(binding);
        if (here.turned) button_run.write(&line.writer, button_names.lookOf(plan.stick(), false, family, facts.words)) catch return error.OutOfMemory;
    };
    button_run.writeBinding(&line.writer, &here.binding, family, facts.words) catch return error.OutOfMemory;
    return line.written();
}

/// What the page's own buttons do, for whoever is at it: `[Enter] change`.
fn keysHint(arena: Allocator, facts: *const Facts) error{OutOfMemory}![]const u8 {
    const Names = []const []const u8;
    // A left hand alone has the tabs for the other pages, and a new button to
    // take an old one's place.
    const own = [_]struct { pad: Names, left: Names, right: Names, keys: Names, key: []const u8, word: []const u8 }{
        .{ .pad = &.{"south"}, .left = &.{"leftshoulder"}, .right = &.{"south"}, .keys = &.{"Return"}, .key = "settings.change", .word = "change" },
        .{ .pad = &.{"west"}, .left = &.{}, .right = &.{"west"}, .keys = &.{"Delete"}, .key = "settings.clear", .word = "clear" },
        .{ .pad = &.{ "leftshoulder", "rightshoulder" }, .left = &.{}, .right = &.{"rightshoulder"}, .keys = &.{ "PageUp", "PageDown" }, .key = "settings.other_pages", .word = "other pages" },
    };
    const hand: one_hand.Hand = if (facts.hand) |plan| plan.hand else .off;
    var line: std.Io.Writer.Allocating = .init(arena);
    const writer = &line.writer;
    for (&own) |*one| {
        const names: Names = if (!facts.on_pad) one.keys else switch (hand) {
            .off => one.pad,
            .left => one.left,
            .right => one.right,
        };
        if (names.len == 0) continue;
        if (line.written().len != 0) writer.writeAll("   ") catch return error.OutOfMemory;
        for (names) |name| {
            button_run.write(writer, button_names.lookOf(name, false, if (facts.on_pad) facts.pad else .keyboard, facts.words)) catch return error.OutOfMemory;
        }
        writer.print(" {s}", .{facts.words.say(one.key, one.word)}) catch return error.OutOfMemory;
    }
    return line.written();
}

/// What a box that waits for an input says.
pub fn pressWhat(device: Device, say_words: player_options.Words) []const u8 {
    return if (device == .pad) say_words.say("settings.press_button", "Press a button") else say_words.say("settings.press_key", "Press a key");
}

/// The line under the list: what the page waits for, what just happened, or
/// what the focus is on.
fn fillHint(arena: Allocator, world: *World, widget: *const SettingsPage, lines: []const Line, facts: *const Facts) error{OutOfMemory}!void {
    const hint = widget.widgets.hint;
    const say_words = facts.words;
    tint(world, hint, "");
    switch (facts.talk) {
        .listening => |wait| {
            const way_out = if (facts.on_pad) say_words.say("settings.give_up_pad", "Esc or Start leaves it as it was.") else say_words.say("settings.give_up", "Esc leaves it as it was.");
            const first = if (sharesOf(widget).text != 0) pressWhat(deviceOf(widget.page) orelse .keyboard, say_words) else "";
            return say(world, hint, try std.fmt.allocPrint(arena, "{s}{s}{s} ({d})", .{ first, if (first.len == 0) "" else ". ", way_out, wait.seconds }));
        },
        .asking => |question| {
            const input_name = try pictured(arena, facts, &question.input, deviceOf(widget.page) orelse .keyboard);
            tint(world, hint, "danger");
            return say(world, hint, try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ input_name, say_words.say("settings.belongs_to", "already does"), question.owner }));
        },
        .none => {},
    }
    if (facts.notice.len != 0) return say(world, hint, facts.notice);
    if (widget.armed) return say(world, hint, say_words.say("settings.reset_hint", "Everything on this page goes back to how the game has it."));
    const line = if (widget.line < lines.len) lines[widget.line] else return say(world, hint, "");
    switch (line) {
        .heading, .player => say(world, hint, ""),
        .option => |option| say(world, hint, player_options.hintOf(option, say_words)),
        .once => say(world, hint, say_words.say("settings.once_hint", "Pressed once, it stays on until the next press.")),
        .control => |at| {
            const control = &facts.rows[at];
            const device = deviceOf(widget.page) orelse .keyboard;
            if (inputAt(facts, control, device, widget.cell)) |own| {
                if (control_rows.clashOf(facts.map, facts.theirs, facts.rows, at, device, &own)) |clash| {
                    var label: [96]u8 = undefined;
                    const owner = if (clash.row) |other| control_rows.labelOf(facts.map, &facts.rows[other], say_words, &label) else facts.map.slice()[clash.action].getName();
                    tint(world, hint, "danger");
                    return say(world, hint, try std.fmt.allocPrint(arena, "{s} {s}", .{ say_words.say("settings.also", "One press also does"), owner }));
                }
            }
            say(world, hint, try keysHint(arena, facts));
        },
    }
}

/// The buttons at the bottom: Reset and Back, or what becomes of a clash.
fn fillAnswers(world: *World, widget: *const SettingsPage, facts: *const Facts) void {
    const buttons = &widget.widgets.answers;
    const say_words = facts.words;
    for (buttons) |button| reach(world, button, facts.talk != .listening);
    if (facts.talk == .asking) {
        const swaps = facts.talk.asking.can_swap;
        say(world, buttons[0], say_words.say("settings.swap", "Swap"));
        say(world, buttons[1], say_words.say("settings.take", "Take it"));
        say(world, buttons[2], say_words.say("settings.both", "Both"));
        say(world, buttons[3], say_words.say("settings.cancel", "Cancel"));
        for (buttons, 0..) |button, index| {
            show(world, button, swaps or index > 1);
            paint(world, button, "", "");
        }
        return;
    }
    say(world, buttons[0], if (widget.armed) say_words.say("settings.reset_sure", "Press again") else say_words.say("settings.reset", "Reset this page"));
    paint(world, buttons[0], "", if (widget.armed) "danger" else "");
    say(world, buttons[1], say_words.say("settings.back", "Back"));
    paint(world, buttons[1], "", "");
    show(world, buttons[0], true);
    show(world, buttons[1], widget.back_button);
    show(world, buttons[2], false);
    show(world, buttons[3], false);
}

/// What a tab says.
pub fn titleOf(page: Page, say_words: player_options.Words) []const u8 {
    return switch (page) {
        .keyboard => say_words.say("settings.keyboard", "Keyboard"),
        .controller => say_words.say("settings.controller", "Controller"),
        .looking => say_words.say("settings.looking", "Looking"),
        .touch => say_words.say("settings.touch", "Touch"),
        .timing => say_words.say("settings.timing", "Playing"),
        .seeing => say_words.say("settings.seeing", "Seeing"),
        .hearing => say_words.say("settings.hearing", "Hearing"),
    };
}

// ─── Turning the page ──────────────────────────────────────────────────────

/// Another page, from its first line.
pub fn open(widget: *SettingsPage, page: Page, focus: Entity) void {
    if (widget.page == page) return;
    // The focus on a tab stays there; on a line it goes to the first one.
    if (spotOf(widget, focus) != null) widget.refocus = true;
    widget.page = page;
    widget.line = 0;
    widget.cell = 0;
    widget.top = 0;
    widget.armed = false;
}

/// The page `by` tabs along, round and round.
pub fn turn(widget: *SettingsPage, facts: *const Facts, by: i8, focus: *Entity) void {
    var buffer: [page_mod.page_count]Page = undefined;
    const pages = pagesOf(widget, facts, &buffer);
    const at: i32 = @intCast(std.mem.indexOfScalar(Page, pages, widget.page) orelse 0);
    const next = pages[@intCast(@mod(at + by, @as(i32, @intCast(pages.len))))];
    const on_tab = focus.* == widget.widgets.tabs[@backingInt(widget.page)];
    open(widget, next, focus.*);
    if (on_tab) focus.* = widget.widgets.tabs[@backingInt(next)];
}

// ─── The focus ─────────────────────────────────────────────────────────────

/// **The next one along a line of buttons**: the tabs, a control's two inputs,
/// the answers. `from` itself at the end of its line; null when it is on none.
/// The screen's own walk goes by whose middle is nearest, and beside a wide
/// button that is often the one above.
fn beside(world: *const World, widget: *const SettingsPage, from: Entity, right: bool) ?Entity {
    if (from == null_entity) return null;
    const row: page_mod.RowWidgets = if (spotOf(widget, from)) |spot| widget.widgets.rows[spot.place] else .{};
    for ([_][]const Entity{ &widget.widgets.tabs, &.{ row.first, row.second }, &widget.widgets.answers }) |line| {
        var index = std.mem.indexOfScalar(Entity, line, from) orelse continue;
        while (if (right) index + 1 < line.len else index > 0) {
            index = if (right) index + 1 else index - 1;
            const button = world.getComponent(line[index], components.Button) orelse continue;
            if (button.visible and button.enabled) return line[index];
        }
        return from;
    }
    return null;
}

const Spot = struct { place: usize, cell: u8 };

/// Which row widget and which of its inputs `entity` is.
fn spotOf(widget: *const SettingsPage, entity: Entity) ?Spot {
    if (entity == null_entity) return null;
    for (widget.widgets.rows[0..widget.inView()], 0..) |*row, place| {
        if (row.first == entity or row.value == entity) return .{ .place = place, .cell = 0 };
        if (row.second == entity) return .{ .place = place, .cell = 1 };
    }
    return null;
}

/// The page remembers the line the focus is on.
fn follow(widget: *SettingsPage, focus: Entity) void {
    const spot = spotOf(widget, focus) orelse return;
    widget.line = @intCast(widget.top + spot.place);
    widget.cell = spot.cell;
}

fn firstLine(lines: []const Line) ?u16 {
    for (lines, 0..) |line, index| if (line.takesFocus()) return @intCast(index);
    return null;
}

/// The remembered line is one that is there, and one in view.
fn keepInView(widget: *SettingsPage, lines: []const Line) void {
    const room = widget.inView();
    if (lines.len == 0) {
        widget.line = 0;
        widget.top = 0;
        return;
    }
    if (widget.line >= lines.len) widget.line = @intCast(lines.len - 1);
    const last_top = lines.len -| room;
    if (widget.top > last_top) widget.top = @intCast(last_top);
    if (widget.line < widget.top) widget.top = widget.line;
    if (widget.line >= widget.top + room) widget.top = @intCast(widget.line + 1 - room);
    // A heading over the first line in view is worth seeing.
    while (widget.top > 0 and widget.line < widget.top - 1 + room and !lines[widget.top - 1].takesFocus()) widget.top -= 1;
}

/// The button of the remembered line.
fn buttonOf(widget: *const SettingsPage, lines: []const Line) Entity {
    if (widget.line >= lines.len or widget.line < widget.top) return null_entity;
    const place = widget.line - widget.top;
    if (place >= widget.inView()) return null_entity;
    const row = &widget.widgets.rows[place];
    return switch (lines[widget.line]) {
        .heading => null_entity,
        .control => if (widget.cell == 1) row.second else row.first,
        else => row.value,
    };
}

/// A focus on a widget that is not shown any more goes to the remembered line,
/// and so does one that was asked to (`refocus`); a question has the focus on
/// its answers, and gives it back.
///
/// ⚠ This is the one place that puts the focus on a line. A button is only
/// somewhere the focus can be once the screen was laid out with it, so whoever
/// takes the input of a frame sets `refocus`: the screen's own walk, which
/// comes right after, gives a focus on anything else to its first button.
fn settle(world: *const World, widget: *SettingsPage, lines: []const Line, facts: *const Facts, focus: *Entity) void {
    const answers = &widget.widgets.answers;
    const asked_to = widget.refocus;
    widget.refocus = facts.talk == .asking;
    if (facts.talk == .asking) {
        if (std.mem.indexOfScalar(Entity, answers, focus.*) == null or !isShown(world, focus.*)) {
            focus.* = if (facts.talk.asking.can_swap) answers[0] else answers[2];
        }
        return;
    }
    // Nothing of the page has the focus: another widget of the screen may.
    const ours = spotOf(widget, focus.*) != null;
    const gone = focus.* == null_entity or !isShown(world, focus.*) or !isReached(world, focus.*);
    if (!ours and !gone and !asked_to) return;
    const wanted = buttonOf(widget, lines);
    if (wanted != null_entity) {
        focus.* = wanted;
        return;
    }
    // The line is a heading now (the wheel moved the list): the nearest line.
    const place = nearestLine(widget, lines) orelse {
        focus.* = widget.widgets.tabs[@backingInt(widget.page)];
        return;
    };
    widget.line = place;
    focus.* = buttonOf(widget, lines);
}

fn nearestLine(widget: *const SettingsPage, lines: []const Line) ?u16 {
    const past = @min(lines.len, widget.top + widget.inView());
    var best: ?u16 = null;
    var least: usize = std.math.maxInt(usize);
    for (widget.top..past) |index| {
        if (!lines[index].takesFocus()) continue;
        const distance = @max(index, widget.line) - @min(index, widget.line);
        if (distance >= least) continue;
        least = distance;
        best = @intCast(index);
    }
    return best;
}

// ─── Pressing ──────────────────────────────────────────────────────────────

/// **Look at a frame of input before the focus walk does.** What the page
/// takes for itself is taken out of `frame`; what is left walks the focus as on
/// any screen. Not to be asked while the page listens.
pub fn input(arena: Allocator, world: *World, entity: Entity, facts: *const Facts, nodes: []const layout_mod.Node, focus: *Entity, frame: *stack.Input, extra: Extra) error{OutOfMemory}!?Action {
    const widget = world.getComponentMut(entity, SettingsPage) orelse return null;
    if (!widget.expanded) return null;
    const asking = facts.talk == .asking;
    if (asking and frame.back) {
        frame.back = false;
        return .{ .answer = null };
    }
    // A click presses what is under the pointer, focused or not.
    var pressed = null_entity;
    var share: ?f32 = null;
    if (frame.click) if (frame.pointer) |point| {
        if (navigation.hit(nodes, point[0], point[1])) |hit| if (isOurs(widget, hit)) {
            frame.click = false;
            focus.* = hit;
            pressed = hit;
            if (rectOf(nodes, hit)) |rect| if (rect.w > 0) {
                share = std.math.clamp((point[0] - rect.x) / rect.w, 0, 1);
            };
        };
    };
    if (pressed == null_entity and frame.accept and isOurs(widget, focus.*)) {
        frame.accept = false;
        pressed = focus.*;
    }
    if (pressed != null_entity) if (std.mem.indexOfScalar(Entity, &widget.widgets.answers, pressed)) |index| {
        if (asking) return .{ .answer = switch (index) {
            0 => .swap,
            1 => .take,
            2 => .both,
            else => null,
        } };
        if (index == 1) return .back;
        if (!widget.armed) {
            widget.armed = true;
            return null;
        }
        widget.armed = false;
        return .reset;
    };
    if (!asking) {
        // Whatever else is done, Reset wants asking for twice again.
        if (pressed != null_entity or frame.up or frame.down or frame.left or frame.right or extra.turn != 0) widget.armed = false;
    }
    if (pressed == null_entity and frame.left != frame.right) if (beside(world, widget, focus.*, frame.right)) |next| {
        frame.left = false;
        frame.right = false;
        focus.* = next;
        return null;
    };
    if (asking) return null;

    if (extra.turn != 0) return .{ .turn = extra.turn };
    for (widget.widgets.tabs, std.enums.values(Page)) |tab, page| {
        if (pressed == tab and tab != null_entity) return .{ .open = page };
    }
    const lines = try linesOf(arena, widget, facts);
    // One line of what was in view stays there, unless it is the only one.
    const by: i32 = @intCast(@max(1, widget.inView() - 1));
    if (pressed != null_entity and pressed == widget.widgets.up) return scrolled(widget, lines, -by, null);
    if (pressed != null_entity and pressed == widget.widgets.down) return scrolled(widget, lines, by, null);
    if (extra.scroll != 0) return scrolled(widget, lines, extra.scroll, focus);

    const spot = spotOf(widget, if (pressed != null_entity) pressed else focus.*) orelse return null;
    const index = widget.top + spot.place;
    if (index >= lines.len) return null;
    if (pressed == null_entity and (frame.up or frame.down)) {
        const next = lineBeside(lines, index, frame.down) orelse {
            // Past its end are the buttons under it, which the screen's walk
            // finds; over its top is the tab of the page it is on.
            const tab = widget.widgets.tabs[@backingInt(widget.page)];
            if (!frame.up or rectOf(nodes, tab) == null) return null;
            frame.up = false;
            focus.* = tab;
            return null;
        };
        frame.up = false;
        frame.down = false;
        widget.line = next;
        widget.cell = spot.cell;
        widget.refocus = true;
        return null;
    }
    switch (lines[index]) {
        .heading => return null,
        .control => |row| {
            if (pressed != null_entity) return .{ .listen = .{ .row = row, .slot = spot.cell } };
            if (extra.clear) return .{ .clear = .{ .row = row, .slot = spot.cell } };
            return null;
        },
        .player => {
            const way = wayOf(frame, pressed != null_entity) orelse return null;
            return .{ .player = way };
        },
        .once => |row| {
            _ = wayOf(frame, pressed != null_entity) orelse return null;
            return .{ .once = row };
        },
        .option => |option| {
            if (option.info().kind == .number) if (share) |at| return .{ .set = .{ .option = option, .share = at } };
            const accepts = pressed != null_entity and option.info().kind != .number;
            const way = wayOf(frame, accepts) orelse return null;
            return .{ .step = .{ .option = option, .direction = way } };
        },
    }
}

/// Left or right as −1 or 1, taken out of the frame; a press goes on to the
/// next.
fn wayOf(frame: *stack.Input, pressed: bool) ?i8 {
    const way: i8 = if (frame.left) -1 else if (frame.right or pressed) 1 else return null;
    frame.left = false;
    frame.right = false;
    return way;
}

fn lineBeside(lines: []const Line, index: usize, down: bool) ?u16 {
    var at = index;
    while (true) {
        if (down) at += 1 else at = std.math.sub(usize, at, 1) catch return null;
        if (at >= lines.len) return null;
        if (lines[at].takesFocus()) return @intCast(at);
    }
}

/// The list moved by `by` lines; the focus stays where it is on the screen.
fn scrolled(widget: *SettingsPage, lines: []const Line, by: i32, focus: ?*Entity) ?Action {
    const last: i32 = @intCast(lines.len -| widget.inView());
    const before = widget.top;
    widget.top = @intCast(std.math.clamp(@as(i32, widget.top) + by, 0, last));
    if (focus) |entity| if (spotOf(widget, entity.*)) |spot| {
        widget.line = @intCast(@min(widget.top + spot.place, lines.len -| 1));
        return null;
    };
    // Pressed with the pointer: the remembered line is one that is in view.
    if (before != widget.top) widget.line = std.math.clamp(widget.line, widget.top, widget.top + @as(u16, @intCast(widget.inView())) - 1);
    return null;
}

/// Whether a widget is one the page made that can have the focus.
pub fn isOurs(widget: *const SettingsPage, entity: Entity) bool {
    if (entity == null_entity) return false;
    if (spotOf(widget, entity) != null) return true;
    if (entity == widget.widgets.up or entity == widget.widgets.down) return true;
    if (std.mem.indexOfScalar(Entity, &widget.widgets.tabs, entity) != null) return true;
    return std.mem.indexOfScalar(Entity, &widget.widgets.answers, entity) != null;
}

fn rectOf(nodes: []const layout_mod.Node, entity: Entity) ?layout_mod.Rect {
    for (nodes) |node| if (node.entity == entity) return node.rect;
    return null;
}

// ─── One widget at a time ──────────────────────────────────────────────────

fn say(world: *World, entity: Entity, line: []const u8) void {
    if (world.getComponentMut(entity, components.Button)) |button| {
        if (!std.mem.eql(u8, button.getLabel(), line)) button.setLabel(line);
    } else if (world.getComponentMut(entity, components.Text)) |text| {
        if (!std.mem.eql(u8, text.getTemplate(), line)) text.setText(line);
    }
}

fn show(world: *World, entity: Entity, visible: bool) void {
    if (world.getComponentMut(entity, components.Panel)) |panel| panel.visible = visible;
    if (world.getComponentMut(entity, components.Button)) |button| button.visible = visible;
    if (world.getComponentMut(entity, components.Text)) |text| text.visible = visible;
    if (world.getComponentMut(entity, components.Bar)) |bar| bar.visible = visible;
}

fn isShown(world: *const World, entity: Entity) bool {
    const own = layout_mod.boxOf(world, entity) orelse return false;
    return own.visible;
}

fn isReached(world: *const World, entity: Entity) bool {
    const button = world.getComponent(entity, components.Button) orelse return true;
    return button.focusable and button.enabled;
}

/// Whether the focus can go there at all.
fn reach(world: *World, entity: Entity, focusable: bool) void {
    if (world.getComponentMut(entity, components.Button)) |button| button.focusable = focusable;
}

fn enable(world: *World, entity: Entity, enabled: bool) void {
    if (world.getComponentMut(entity, components.Button)) |button| button.enabled = enabled;
}

/// A button's own colour and its words', theme roles; empty is the theme's.
fn paint(world: *World, entity: Entity, color: []const u8, text_color: []const u8) void {
    const button = world.getComponentMut(entity, components.Button) orelse return;
    ui_common.setString(&button.color, &button.color_len, color);
    ui_common.setString(&button.text_color, &button.text_color_len, text_color);
}

fn tint(world: *World, entity: Entity, color: []const u8) void {
    const text = world.getComponentMut(entity, components.Text) orelse return;
    ui_common.setString(&text.color, &text.color_len, color);
}

/// The name of the row the focus is on is in bold: the ring is at the other
/// end of the row.
fn light(world: *World, entity: Entity, lit: bool) void {
    const text = world.getComponentMut(entity, components.Text) orelse return;
    text.weight = if (lit) .bold else .regular;
}

test {
    _ = @import("settings_page_tests.zig");
}
