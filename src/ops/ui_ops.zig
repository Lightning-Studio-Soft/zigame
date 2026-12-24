//! **What the game's screens show** (docs/UI.md -> "Lists", "Bindings"): the
//! tables behind their lists, the names their lines may say, and the layout every
//! host draws and every press is found in. `screen_ops.zig` shows and hides the
//! screens and runs their frame.
//!
//! A table is filled by a script (`zigame.ui.set_items`), from a file of the
//! project, or from a component of the game's. The last two are read here, when a
//! screen that shows them is up and what they are read from has changed.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_fonts = @import("../project/fonts.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const hands_ops = @import("hands_ops.zig");
const player_ops = @import("player_ops.zig");
const film_ops = @import("film_ops.zig");
const typing_ops = @import("typing_ops.zig");
const question_ops = @import("question_ops.zig");
const carry_ops = @import("carry_ops.zig");
const motion_ops = @import("motion_ops.zig");
const language_ops = @import("language_ops.zig");
const keyboard_ops = @import("keyboard_ops.zig");
const value_ops = @import("value_ops.zig");
const screen_ops = @import("screen_ops.zig");
const ui_bindings = @import("../scripting/ui_bindings.zig");
const ui = @import("../ui/mod.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const World = world_mod.World;
const Node = ui.layout.Node;

/// **What the screens keep on the `Session`.**
pub const State = struct {
    /// The rows of every list, by what the list calls them.
    tables: ui.data.Store,
    /// The faces their words are measured with.
    fonts: ui.fonts.Fonts,
    /// A screen's own file open as the scene: laid out like a shown screen, as
    /// something being worked on.
    own: ui.view.View,
    /// Moves when a file a list may show changed on disk.
    files: u64 = 1,
    /// Page Up and Page Down held.
    page_repeat: ui.navigation.Repeat = .{},
    /// The pointer and what a window over the running game takes.
    hands: hands_ops.Hands = .{},
    /// The keyboard while a field is typed in, and the one on the screen for a pad.
    typing: typing_ops.State,
    keyboard: keyboard_ops.State = .{},
    /// What the player is asked, one at a time.
    asks: question_ops.State = .{},
    /// What the player drags.
    hand: carry_ops.State = .{},
    /// What moves, and whether the player wants that.
    motion: motion_ops.State = .{},
    /// What of the window is not to be used, as its host says.
    edges: ui.layout.Edges = .{},
    /// Where the player's windows were as the recording began that is played again: read
    /// and written instead of their own file, and still there when a scene is loaded.
    recorded_windows: ?ui.window_places.WindowPlaces = null,
    /// The last name a widget was bound to that nothing in the game goes by.
    unknown_bind: u64 = 0,
    /// The game runs in a match whose worlds are the same on every machine, lockstep or
    /// rollback (`net/driver.zig` says so), and what a screen may not do there was said.
    is_shared: bool = false,
    has_told_match: bool = false,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{
            .tables = .init(allocator),
            .fonts = .init(allocator, project_fonts.get),
            .own = .init(allocator),
            .typing = .init(allocator),
        };
    }

    pub fn deinit(self: *State) void {
        self.tables.deinit();
        self.fonts.deinit();
        self.own.deinit();
        self.typing.deinit();
        self.hand.reset();
        self.* = undefined;
    }

    /// Forget what the game that stopped had put in them.
    pub fn reset(self: *State) void {
        self.tables.clear();
        // What it knows of its lists goes by those tables.
        const allocator = self.own.allocator;
        self.own.deinit();
        self.own = .init(allocator);
        self.page_repeat.reset();
        self.asks.reset();
        self.hand.reset();
        self.has_told_match = false;
    }
};

/// Everything a line on a screen may name. `view` is the screen's, for what its
/// lists say.
pub fn sourcesOf(self: *Session, world: *const World, view: *ui.view.View) ui.bindings.Sources {
    return .{
        .game = &self.world,
        .registry = &self.registry,
        .strings = &self.strings,
        .extra = gameflow_ops.bindingSource(self),
        .time = self.elapsed,
        .own = .{ .world = world, .view = view, .tables = &self.screen_state.tables },
    };
}

/// Who a screen is laid out for.
pub const Reader = enum {
    /// The player: a list shows the rows there are.
    player,
    /// Nobody yet, a screen measured while it is not up: a list no script has
    /// filled shows its template once, so that its row is measured too.
    measure,
    /// Whoever works on its file: the same, and nothing on it is hidden.
    author,
};

/// **Lay a screen out as it is now**, from the last frame when nothing it shows
/// changed. The nodes stay as they are until the same screen is laid out for the
/// same size again. `enlarge` is asked how much larger than it was made it is.
pub fn layoutOf(self: *Session, world: *const World, view: *ui.view.View, focus: ui.layout.Entity, width: u32, height: u32, reader: Reader, enlarge: ?ui.enlarge.Ask) error{OutOfMemory}![]const Node {
    readTables(self, world);
    var names = ui.names.Names{ .sources = sourcesOf(self, world, view) };
    names.own = names.sources.own;
    // A picture at another size is of no window there is.
    const is_window = width == self.ui_width and height == self.ui_height;
    return ui.kept.nodes(self.allocator, world, .{
        .width = width,
        .height = height,
        .edges = if (is_window) self.screen_state.edges else .{},
        .theme = &self.theme,
        .focus = focus,
        .enlarge = enlarge,
        // Nothing in this tier draws. The synthetic advance is what the lint
        // was made for; words that are put in lines go by the fonts themselves.
        .measure = ui.layout.syntheticMeasure(),
        .view = view,
        .data = &self.screen_state.tables,
        .fonts = &self.screen_state.fonts,
        .strings = &self.strings,
        .outside = names.outside(),
        .environment = environmentOf(self),
        .is_design = reader == .author,
        .draws_templates = reader != .player,
        .is_stopped = self.play_state == .stopped,
    }, is_window);
}

/// **What of the window is not to be used**, as its machine says: left, top, right and
/// bottom, in the window's pixels. A host calls it whenever that may be another.
pub fn setEdges(self: *Session, given: [4]f32) void {
    self.screen_state.edges = .of(given, .{ self.ui_width, self.ui_height });
}

/// **A screen's own file, open as the scene**: as it is written, and each list
/// with its template once where no table says more.
pub fn designNodes(self: *Session, width: u32, height: u32) error{OutOfMemory}![]const Node {
    return layoutOf(self, &self.world, &self.screen_state.own, ui.stack.null_entity, width, height, .author, null);
}

/// `nodes` at the end of `out`, which may hold other screens' already.
pub fn appendNodes(allocator: std.mem.Allocator, nodes: []const Node, out: *std.ArrayList(Node)) error{OutOfMemory}!void {
    return appendPart(allocator, nodes, 0, out);
}

/// The same for the nodes from `from` on, whose parents are among them.
pub fn appendPart(allocator: std.mem.Allocator, nodes: []const Node, from: usize, out: *std.ArrayList(Node)) error{OutOfMemory}!void {
    const base = out.items.len;
    try out.ensureUnusedCapacity(allocator, nodes.len - from);
    for (nodes[from..]) |node| {
        var placed = node;
        placed.parent = if (node.parent) |parent| (if (parent >= from) base + parent - from else null) else null;
        out.appendAssumeCapacity(placed);
    }
}

/// Where what is over the other screens begins (`Node.over`): it is laid out last.
pub fn overFrom(nodes: []const Node) usize {
    var from = nodes.len;
    while (from > 0 and nodes[from - 1].over) from -= 1;
    return from;
}

/// Moves when the theme, the strings, the fonts, the window's edges, how large the
/// player wants the words or how much of the window a film's bar has are others.
fn environmentOf(self: *Session) u64 {
    const edges = std.hash.Wyhash.hash(14, std.mem.asBytes(&self.screen_state.edges));
    const wanted: u32 = @bitCast(player_ops.textSize(self));
    const bar: u32 = @bitCast(film_ops.barBelow(self, self.ui_width, self.ui_height));
    const parts = [_]u64{ self.theme.stamp(), self.strings.stamp, project_fonts.generation(), edges, wanted, bar };
    return std.hash.Wyhash.hash(13, std.mem.asBytes(&parts));
}

/// Read what the lists of `world` show and no script gives, where it changed.
fn readTables(self: *Session, world: *const World) void {
    inline for (.{ components.List, components.Dropdown, components.Tooltip }) |Widget| {
        for (world.entitiesWith(Widget)) |entity| {
            const widget = world.getComponent(entity, Widget) orelse continue;
            readFor(self, world, entity, widget.getItems());
            if (Widget == components.Tooltip) readFor(self, world, entity, widget.getCompare());
        }
    }
}

fn readFor(self: *Session, world: *const World, entity: ui.layout.Entity, source: []const u8) void {
    readTable(self, source) catch |err| {
        log.warn("\"{s}\": \"{s}\" not read ({s})", .{ world.getName(entity) orelse "", source, @errorName(err) });
    };
}

fn readTable(self: *Session, source: []const u8) !void {
    const state = &self.screen_state;
    if (source.len == 0) return;
    if (std.mem.eql(u8, source, ui.languages.table_name)) return language_ops.fillTable(self);
    if (ui.data_json.isFile(source)) {
        const set = try state.tables.open(source);
        if (set.origin == state.files) return;
        // Said once for every change of the file, not once a frame.
        set.origin = state.files;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const address = ui.data_json.Address.of(source);
        const bytes = self.project.readFile(arena.allocator(), address.path, ui.data_json.max_file_bytes) catch |err| {
            set.clear();
            return err;
        };
        // Half a file, or a slip in it: the rows that were there stay.
        const rows = try ui.data_json.read(arena.allocator(), bytes, address.member);
        return set.replace(rows);
    }
    const address = ui.data_source.Address.of(source) orelse return;
    const set = try state.tables.open(source);
    const seen = ui.data_source.fingerprint(&self.world, &self.registry, address);
    if (set.origin == seen) return;
    set.origin = seen;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const rows = try ui.data_source.read(arena.allocator(), &self.world, &self.registry, address);
    return set.replace(rows orelse &.{});
}

/// What happened on a screen, to the scripts (`zigame.on("ui_click", …)`): once a
/// frame at most for each, so a game whose scripts ask for none pays nothing.
pub fn tellScripts(ctx: *anyopaque, instance: *ui.Instance, event: *const components.event_bus.Event) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const scripts = self.scripts orelse return;
    const name = event.kind.screenEventName() orelse return;
    if (!scripts.hasListener(name)) return;
    var happening = ui_bindings.Happening{
        .event = name,
        .screen = instance.name(),
        .widget = instance.world.getName(event.source) orelse "",
    };
    const own = ui.names.Own{ .world = &instance.world, .view = &instance.view, .tables = &self.screen_state.tables };
    if (ui.names.rowOf(own, event.source, event.row)) |row| {
        happening.row = &row.set.rows.items[row.index];
        happening.place = row.index;
    }
    var buffer: [ui.words.value_room]u8 = undefined;
    happening.value = switch (event.kind) {
        .link, .menu => .{ .text = instance.view.followed.items },
        .yes, .no => .{ .text = event.name() },
        .drag, .drop, .refuse, .discard => .none,
        else => value_ops.read(self, instance, event.source, event.row, &buffer) orelse .none,
    };
    switch (event.kind) {
        .drag, .drop, .refuse, .discard => happening.drag = carry_ops.forScripts(self),
        else => {},
    }
    scripts.queueUiEvent(&happening);
}

// ─── Fields ──────────────────────────────────────────────────────────────────

/// What stands in a `TextField`; null when the widget is none.
pub fn fieldText(instance: *ui.Instance, entity: ui.layout.Entity) ?[]const u8 {
    const field = instance.world.getComponent(entity, components.TextField) orelse return null;
    if (instance.view.fields.get(entity)) |held| return held.edit.getText();
    return field.getText();
}

/// Other words into a `TextField`, by a script: `change` is what a person does.
pub fn setFieldText(instance: *ui.Instance, entity: ui.layout.Entity, text: []const u8) bool {
    const field = instance.world.getComponent(entity, components.TextField) orelse return false;
    const rules = ui.field_layout.rulesOf(field);
    const held = instance.view.fieldOf(entity, field.getText(), rules) catch return false;
    const changes = held.edit.changes;
    held.edit.setText(text, rules) catch return false;
    if (held.edit.changes != changes) instance.view.touch();
    return true;
}

/// The keys go to a `TextField` from the next frame on; to anything else, nothing.
pub fn typeInto(instance: *ui.Instance, entity: ui.layout.Entity) void {
    const field = instance.world.getComponent(entity, components.TextField) orelse return;
    if (!field.enabled or !field.visible) return;
    const held = instance.view.fieldOf(entity, field.getText(), ui.field_layout.rulesOf(field)) catch return;
    held.edit.moveTo(.{ .index = held.edit.getText().len, .lean = .before }, false);
    instance.view.startTyping(entity);
}

const ListFound = struct { instance: *ui.Instance, held: *ui.view.ListView, set: *ui.data.Set, entity: ui.layout.Entity, list: *const components.List };

/// A list by its name on a shown screen; an empty `screen` is every one, the front
/// one first.
fn findList(self: *Session, screen: []const u8, name: []const u8) ?ListFound {
    const shown = self.screens.shown();
    var at = shown.len;
    while (at > 0) {
        at -= 1;
        const instance = shown[at];
        if (screen.len != 0 and !std.mem.eql(u8, instance.name(), screen)) continue;
        for (instance.world.entitiesWith(components.List)) |entity| {
            const called = instance.world.getName(entity) orelse continue;
            if (!std.mem.eql(u8, called, name)) continue;
            // One in a list's row is there once for every row, and nothing is chosen in it.
            if (ui.list_layout.listAround(&instance.world, entity) != null) continue;
            const list = instance.world.getComponent(entity, components.List) orelse continue;
            const held = instance.view.listOf(entity) catch return null;
            const set = self.screen_state.tables.find(list.getItems()) orelse return null;
            return .{ .instance = instance, .held = held, .set = set, .entity = entity, .list = list };
        }
    }
    return null;
}

/// `zigame.ui.value`: what a widget holds; null for no such widget, or one that holds
/// nothing.
pub fn scriptValue(ctx: *anyopaque, screen: []const u8, widget: []const u8, buffer: []u8) ?ui.data.Value {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const hit = screen_ops.findScreenWidget(self, screen, widget) orelse return null;
    return value_ops.read(self, hit.instance, hit.entity, 0, buffer);
}

/// `zigame.ui.set_value`.
pub fn scriptSetValue(ctx: *anyopaque, screen: []const u8, widget: []const u8, value: ui.data.Value) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const hit = screen_ops.findScreenWidget(self, screen, widget) orelse return false;
    return value_ops.set(self, hit.instance, hit.entity, value);
}

/// `zigame.ui.selected`.
pub fn scriptSelected(ctx: *anyopaque, screen: []const u8, list: []const u8, places: []usize) ?ui_bindings.Chosen {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const found = findList(self, screen, list) orelse return null;
    var count: usize = 0;
    for (found.held.selected.keys()) |row| {
        const place = found.set.indexOf(row) orelse continue;
        if (count < places.len) places[count] = place;
        count += 1;
    }
    return .{ .set = found.set, .count = count };
}

/// `zigame.ui.select` and `zigame.ui.scroll_to`.
pub fn scriptAct(ctx: *anyopaque, verb: ui_bindings.ListsHook.Verb, screen: []const u8, list: []const u8, place: ?usize) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const found = findList(self, screen, list) orelse return false;
    const row: u32 = if (place) |number| (if (number < found.set.count()) found.set.rows.items[number].identity else return false) else 0;
    switch (verb) {
        .select => {
            if (row == 0 or found.list.select != .many) found.held.selected.clearRetainingCapacity();
            if (row != 0) found.held.selected.put(found.held.allocator, row, {}) catch return false;
        },
        .scroll => {
            if (row == 0) return false;
            found.held.wanted = row;
            found.held.follows = false;
        },
    }
    found.instance.view.touch();
    return true;
}

/// A file of tables changed on disk: the lists that show one read it again on
/// the next frame.
pub fn onFileChanged(self: *Session) void {
    self.screen_state.files +%= 1;
}

test {
    _ = @import("ui_ops_tests.zig");
    _ = @import("rich_ops_tests.zig");
}
