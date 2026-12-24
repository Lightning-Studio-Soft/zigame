//! **What a player is doing with a screen** (docs/UI.md -> "Lists",
//! "Scrolling"): how far its areas and lists are scrolled, which rows are chosen,
//! what the pointer is over. A screen's file says none of it and no entity holds
//! it, so it goes when the screen goes.
//!
//! The layout reads it and the input writes it; `revision` moves with every
//! change that is seen, which is how a screen nobody touched is laid out once and
//! not sixty times a second (`kept.zig`).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const data = @import("data.zig");
const words = @import("words.zig");
const strings_mod = @import("strings.zig");
const conditions = @import("conditions.zig");
const edit_mod = @import("edit.zig");
const list_order = @import("list_order.zig");
const scroll_mod = @import("scroll.zig");
const kept_mod = @import("kept.zig");
const navigation = @import("navigation.zig");
const values_mod = @import("values.zig");
const windows_mod = @import("windows.zig");
const popup_mod = @import("popup.zig");
const tips_mod = @import("tips.zig");
const carry_mod = @import("carry.zig");
const motions_mod = @import("motions.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
pub const Scroll = scroll_mod.Scroll;

/// The rows of a `Spot` that are no row of a table: a list's scroll bar, and its
/// header's columns, counted up from the first. A table never counts so far.
pub const first_piece: u32 = 0xFFFF_FF00;
pub const header_row: u32 = first_piece;
pub const horizontal_bar: u32 = 0xFFFF_FFFE;
pub const vertical_bar: u32 = 0xFFFF_FFFF;

/// One place on a screen: a widget, or a widget in one row of a list (a list
/// with a row is that row itself).
pub const Spot = struct {
    entity: Entity = null_entity,
    /// The row's identity in its table; 0 outside a list.
    row: u32 = 0,
    /// Which of the widget's own pieces that are pressed by themselves, from 1 (a tab, a
    /// line of a menu); 0 is the widget.
    piece: u32 = 0,

    pub fn is(self: Spot, other: Spot) bool {
        return self.entity == other.entity and self.row == other.row and self.piece == other.piece;
    }

    /// The same widget in the same row, whichever piece of it.
    pub fn isWith(self: Spot, other: Spot) bool {
        return self.entity == other.entity and self.row == other.row;
    }

    pub fn isNone(self: Spot) bool {
        return self.entity == null_entity;
    }
};

/// A panel that scrolls.
pub const Area = struct {
    x: Scroll = .{},
    y: Scroll = .{},
};

/// What stands in a `TextField` while its screen is up.
pub const Field = struct {
    edit: edit_mod.Edit,
    /// The state of it the last layout showed: when it is another, the caret has to
    /// come into sight.
    seen: u64 = 0,
    /// What its file said it begins with, and what that came to: as long as this is
    /// what stands in it, nobody has touched it.
    begins: u64 = 0,
    began: u64 = 0,

    pub fn deinit(self: *Field) void {
        self.edit.deinit();
    }

    fn begin(self: *Field, begins: []const u8, rules: edit_mod.Rules) error{OutOfMemory}!void {
        try self.edit.setText(begins, rules);
        self.begins = std.hash.Wyhash.hash(0, begins);
        self.began = std.hash.Wyhash.hash(0, self.edit.getText());
    }
};

/// How long the caret is there, and then is not, in frames.
const blink_frames: u32 = 32;

/// What the pointer's button holds since it went down.
pub const Hold = struct {
    kind: Kind = .none,
    spot: Spot = .{},
    /// Where it went down, and where it was a frame ago.
    at: [2]f32 = .{ 0, 0 },
    last: [2]f32 = .{ 0, 0 },
    /// The panel or list whose page or bar it is, and how far that was scrolled.
    area: Entity = null_entity,
    from: [2]f64 = .{ 0, 0 },
    /// From the thumb's start to the pointer, pixels at 1080p.
    within: f64 = 0,
    /// What goes into the hand when a press turns out to be a drag.
    lifts: ?Taken = null,
    is_upright: bool = true,
    /// How fast the page goes, pixels at 1080p a frame.
    speed: [2]f64 = .{ 0, 0 },

    pub const Kind = enum {
        none,
        /// Something in a page that may turn out to be dragged.
        press,
        /// The page itself.
        page,
        /// A scroll bar's thumb.
        thumb,
        /// Letters of the field being typed in: what is chosen follows the pointer.
        letters,
        /// A slider's knob.
        knob,
        /// A model that is turned round.
        turn,
        /// A window, or an edge of it (`windows.zig`).
        window,
    };
};

/// What a person takes from a screen, for whoever has the hand (`ops/carry_ops.zig`).
pub const Taken = struct {
    spot: Spot,
    /// From its corner to the pointer, and how big it is, pixels at 1080p.
    grip: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 0, 0 },
    /// Taken with keys or a pad: it goes with the focus.
    by_keys: bool = false,
    /// Only half of so many.
    is_half: bool = false,
};

/// How much work the layouts of one screen were; what the tests hold a list to.
pub const Stats = struct {
    /// Whole passes over the screen's widgets…
    passes: u64 = 0,
    /// …and the times one was not needed.
    unchanged: u64 = 0,
    /// Rows laid out from their template…
    rows_laid: u64 = 0,
    /// …and rows that only moved.
    rows_kept: u64 = 0,
    /// Times a list was filtered and sorted.
    orders: u64 = 0,
};

pub const View = struct {
    allocator: std.mem.Allocator,
    /// Moves when anything here that is drawn changes.
    revision: u64 = 1,
    /// What the pointer is over: the widget, and the list's row it is in.
    hover: Spot = .{},
    hover_row: Spot = .{},
    pressed: Spot = .{},
    /// The row the focus is in (`Instance.focus` is the widget), 0 outside a list, and
    /// the piece of the widget it is on.
    focus_row: u32 = 0,
    focus_piece: u32 = 0,
    /// What the widgets that hold a value hold (`values.zig`).
    values: values_mod.Values = .{},
    /// The list that is open over the screen: a drop-down's, a menu.
    popup: ?popup_mod.Popup = null,
    /// What a widget says of itself, over the screen too.
    tips: tips_mod.Tips = .{},
    /// Where the player put its windows, and what of one somebody has hold of.
    windows: windows_mod.Windows = .{},
    /// What comes, goes and answers on it, and how far that is.
    motions: motions_mod.Motions = .{},
    /// The page was turned from somewhere in it: the focus finds a place in the next one.
    turned: bool = false,
    /// The way the focus went last, while it is not known whether the row it came
    /// to has anything to focus.
    walked: ?navigation.Direction = null,
    hold: Hold = .{},
    /// What was taken in this frame.
    taken: ?Taken = null,
    /// What is in the hand, while something is: every slot of the screen is marked for it.
    carried: ?*const carry_mod.Carried = null,
    /// The slot it would go to if it were let go now.
    wanted: Spot = .{},
    /// Frames of input this screen has had, and what was pressed last at which.
    clock: u32 = 0,
    pressed_last: Spot = .{},
    pressed_at: u32 = 0,
    /// Frames the 3D models on it have stood there, and those in which the ones that turn
    /// by themselves did.
    model_frames: u32 = 0,
    turning_frames: u32 = 0,
    /// The model a stick is turning.
    stick_turns: Spot = .{},
    /// How many times in a row: once puts the caret, twice chooses a word, three
    /// times the line.
    pressed_times: u8 = 0,
    areas: std.AutoArrayHashMapUnmanaged(Entity, *Area) = .empty,
    lists: std.AutoArrayHashMapUnmanaged(Entity, *ListView) = .empty,
    fields: std.AutoArrayHashMapUnmanaged(Entity, *Field) = .empty,
    /// The field that is typed in, and when its caret last moved: it does not blink
    /// while somebody types.
    typing: Entity = null_entity,
    caret_at: u32 = 0,
    /// A field that only shows what is typed into another screen's: it has the caret,
    /// and nobody comes to it.
    mirror: Entity = null_entity,
    /// The field to empty once what was submitted has been read, and the frame from
    /// which on it has been.
    clears: Entity = null_entity,
    clears_at: u32 = 0,
    /// What was copied or cut out of a field this frame, for the clipboard.
    copied: std.ArrayList(u8) = .empty,
    /// What the link stands for that was pressed last, or the line of a menu that was
    /// taken.
    followed: std.ArrayList(u8) = .empty,
    /// The screen's rectangles as they were last laid out, for two window sizes.
    kept: [2]?*kept_mod.Kept = .{ null, null },
    outside: OutsideNames = .{},
    stats: Stats = .{},

    pub fn init(allocator: std.mem.Allocator) View {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *View) void {
        for (self.areas.values()) |area| self.allocator.destroy(area);
        self.areas.deinit(self.allocator);
        for (self.lists.values()) |list| {
            list.deinit();
            self.allocator.destroy(list);
        }
        self.lists.deinit(self.allocator);
        for (self.fields.values()) |field| {
            field.deinit();
            self.allocator.destroy(field);
        }
        self.fields.deinit(self.allocator);
        self.values.deinit(self.allocator);
        self.tips.deinit(self.allocator);
        self.windows.deinit(self.allocator);
        self.motions.deinit(self.allocator);
        self.copied.deinit(self.allocator);
        self.followed.deinit(self.allocator);
        for (self.kept) |held| if (held) |kept| {
            kept.deinit();
            self.allocator.destroy(kept);
        };
        self.outside.deinit(self.allocator);
        self.* = undefined;
    }

    /// Something drawn has changed.
    pub fn touch(self: *View) void {
        self.revision +%= 1;
    }

    pub fn setHover(self: *View, spot: Spot, row: Spot) void {
        if (self.hover.is(spot) and self.hover_row.is(row)) return;
        self.hover = spot;
        self.hover_row = row;
        self.touch();
    }

    pub fn setCarried(self: *View, carried: ?*const carry_mod.Carried, wanted: Spot) void {
        if (self.carried == carried and self.wanted.is(wanted)) return;
        self.carried = carried;
        self.wanted = wanted;
        self.touch();
    }

    pub fn setPressed(self: *View, spot: Spot) void {
        if (self.pressed.is(spot)) return;
        self.pressed = spot;
        self.touch();
    }

    /// Where in its widget the focus is.
    pub fn setFocusPlace(self: *View, row: u32, piece: u32) void {
        if (self.focus_row == row and self.focus_piece == piece) return;
        self.focus_row = row;
        self.focus_piece = piece;
        self.touch();
    }

    /// The open list goes, and nothing was chosen in it.
    pub fn closePopup(self: *View) void {
        if (self.popup == null) return;
        self.popup = null;
        self.touch();
    }

    pub fn areaOf(self: *View, entity: Entity) error{OutOfMemory}!*Area {
        if (self.areas.get(entity)) |area| return area;
        const area = try self.allocator.create(Area);
        area.* = .{};
        self.areas.put(self.allocator, entity, area) catch |err| {
            self.allocator.destroy(area);
            return err;
        };
        return area;
    }

    pub fn listOf(self: *View, entity: Entity) error{OutOfMemory}!*ListView {
        if (self.lists.get(entity)) |list| return list;
        const list = try self.allocator.create(ListView);
        list.* = .{ .allocator = self.allocator };
        self.lists.put(self.allocator, entity, list) catch |err| {
            self.allocator.destroy(list);
            return err;
        };
        return list;
    }

    /// The text of a field, which begins as `begins` says when it was never seen.
    pub fn fieldOf(self: *View, entity: Entity, begins: []const u8, rules: edit_mod.Rules) error{OutOfMemory}!*Field {
        if (self.fields.get(entity)) |field| return field;
        const field = try self.allocator.create(Field);
        field.* = .{ .edit = .init(self.allocator) };
        errdefer {
            field.deinit();
            self.allocator.destroy(field);
        }
        try field.begin(begins, rules);
        try self.fields.put(self.allocator, entity, field);
        return field;
    }

    /// The same for the layout, which knows what `begins` says by now: it may be a value
    /// that changes (`{hero_name}`), or be edited while the screen is up. A field nobody
    /// has touched goes along.
    pub fn fieldFor(self: *View, entity: Entity, begins: []const u8, rules: edit_mod.Rules) error{OutOfMemory}!*Field {
        const field = try self.fieldOf(entity, begins, rules);
        const said = std.hash.Wyhash.hash(0, begins);
        if (field.begins == said) return field;
        if (self.typing != entity and field.began == std.hash.Wyhash.hash(0, field.edit.getText())) {
            try field.begin(begins, rules);
        } else {
            field.begins = said;
        }
        return field;
    }

    /// The text of the field being typed in; null when none is.
    pub fn typed(self: *const View) ?*Field {
        if (self.typing == null_entity) return null;
        return self.fields.get(self.typing);
    }

    /// The keys are this field's from here on.
    pub fn startTyping(self: *View, entity: Entity) void {
        self.caret_at = self.clock;
        if (self.typing == entity) return;
        self.stopTyping();
        self.typing = entity;
        self.touch();
    }

    pub fn stopTyping(self: *View) void {
        if (self.typing == null_entity) return;
        if (self.typed()) |field| field.edit.compose("", 0, 0) catch {};
        self.typing = null_entity;
        if (self.hold.kind == .letters) self.hold = .{};
        self.touch();
    }

    /// What was submitted has been read: a chat's line is empty again.
    pub fn clearSubmitted(self: *View) void {
        const field = self.fields.get(self.clears) orelse return;
        if (self.clears_at > self.clock) return;
        self.clears = null_entity;
        field.edit.setText("", .{}) catch {};
        self.touch();
    }

    /// Whether `entity` is the field that shows a caret.
    pub fn hasCaret(self: *const View, entity: Entity) bool {
        return entity != null_entity and (self.typing == entity or self.mirror == entity);
    }

    /// **What a script writes on a screen that is in no widget** (`zigame.ui.set_text` on
    /// a field, `set_focus`), for a chunk that fails and is taken back
    /// (`ops/lua_take_back.zig`).
    pub const Written = struct {
        focus_row: u32,
        focus_piece: u32,
        typing: Entity,
        caret_at: u32,
        clears: Entity,
        clears_at: u32,
        /// What stands in each field, and which it is.
        fields: std.AutoArrayHashMapUnmanaged(Entity, edit_mod.Edit) = .empty,

        pub fn of(view: *const View) error{OutOfMemory}!Written {
            var made: Written = .{
                .focus_row = view.focus_row,
                .focus_piece = view.focus_piece,
                .typing = view.typing,
                .caret_at = view.caret_at,
                .clears = view.clears,
                .clears_at = view.clears_at,
            };
            errdefer made.deinit(view.allocator);
            try made.fields.ensureTotalCapacity(view.allocator, view.fields.count());
            for (view.fields.keys(), view.fields.values()) |entity, field| {
                made.fields.putAssumeCapacity(entity, try field.edit.copy());
            }
            return made;
        }

        pub fn deinit(self: *Written, allocator: std.mem.Allocator) void {
            for (self.fields.values()) |*edit| edit.deinit();
            self.fields.deinit(allocator);
        }
    };

    /// All of it as it was. What `before` holds of a field afterwards is what stood there
    /// just now.
    pub fn putBack(self: *View, before: *Written) void {
        self.focus_row = before.focus_row;
        self.focus_piece = before.focus_piece;
        self.typing = before.typing;
        self.caret_at = before.caret_at;
        self.clears = before.clears;
        self.clears_at = before.clears_at;
        var index = self.fields.count();
        while (index > 0) {
            index -= 1;
            const field = self.fields.values()[index];
            const was = before.fields.getPtr(self.fields.keys()[index]) orelse {
                // Nobody had seen it: it begins as its file says.
                field.deinit();
                self.allocator.destroy(field);
                self.fields.orderedRemoveAt(index);
                continue;
            };
            if (field.edit.revision == was.revision) continue;
            std.mem.swap(edit_mod.Edit, &field.edit, was);
            // Whoever goes by the two numbers sees another text, which it is.
            field.edit.revision = was.revision +% 1;
            field.edit.changes = was.changes +% 1;
        }
        self.touch();
    }

    /// How much larger than it was made the screen was when it was last asked for
    /// (`enlarge.zig`).
    pub fn larger(self: *const View) f32 {
        return if (self.kept[0]) |last| last.larger.larger else 1;
    }

    /// Whether the caret is there in this frame, or between two blinks.
    pub fn showsCaret(self: *const View) bool {
        return (self.clock -% self.caret_at) / blink_frames % 2 == 0;
    }

    /// **The screen's widgets are other ones now** (its file was read again): what
    /// was scrolled, chosen and sorted goes to the widget of the same name, and
    /// nothing laid out from the old ones is used again.
    pub fn follow(self: *View, from: *const World, to: *const World) void {
        const typing = named(components.TextField, to, from.getName(self.typing) orelse "");
        self.areas = broughtOver(Area, components.Panel, self.allocator, &self.areas, from, to);
        self.lists = broughtOver(ListView, components.List, self.allocator, &self.lists, from, to);
        self.fields = broughtOver(Field, components.TextField, self.allocator, &self.fields, from, to);
        self.typing = if (self.fields.contains(typing)) typing else null_entity;
        self.values.follow(self.allocator, from, to);
        self.windows.follow(self.allocator, Followed{ .from = from, .to = to });
        self.motions.follow(self.allocator, from, to);
        self.popup = null;
        self.tips.clear(self.allocator);
        // Their boxes may be other ones: the caret comes into sight again.
        for (self.fields.values()) |field| field.seen = 0;
        for (self.lists.values()) |list| {
            list.template = null_entity;
            list.template_seen = null;
            list.template_hash = 0;
            list.wanted = 0;
            // Rows may be taller now: it is the one at the top that stays there.
            list.is_adrift = true;
        }
        for (&self.kept) |*held| if (held.*) |kept| {
            kept.deinit();
            self.allocator.destroy(kept);
            held.* = null;
        };
        self.outside.seen = null;
        self.hover = .{};
        self.hover_row = .{};
        self.pressed = .{};
        self.pressed_last = .{};
        self.hold = .{};
        self.walked = null;
        self.touch();
    }

    /// The same map by the entities that have the old ones' names in `to`, and
    /// still are what this is kept for.
    fn broughtOver(
        comptime Value: type,
        comptime Widget: type,
        allocator: std.mem.Allocator,
        map: *std.AutoArrayHashMapUnmanaged(Entity, *Value),
        from: *const World,
        to: *const World,
    ) std.AutoArrayHashMapUnmanaged(Entity, *Value) {
        var out: std.AutoArrayHashMapUnmanaged(Entity, *Value) = .empty;
        for (map.keys(), map.values()) |old, value| {
            const name = from.getName(old) orelse "";
            const entity = named(Widget, to, name);
            if (entity != null_entity and !out.contains(entity)) {
                if (out.put(allocator, entity, value)) |_| continue else |_| {}
            }
            if (@hasDecl(Value, "deinit")) value.deinit();
            allocator.destroy(value);
        }
        map.deinit(allocator);
        return out;
    }

    /// Which window an old one is now.
    const Followed = struct {
        from: *const World,
        to: *const World,

        pub fn other(self: Followed, old: Entity) Entity {
            return named(components.Window, self.to, self.from.getName(old) orelse "");
        }
    };

    fn named(comptime Widget: type, world: *const World, name: []const u8) Entity {
        if (name.len == 0) return null_entity;
        for (world.entitiesWith(Widget)) |entity| {
            if (std.mem.eql(u8, world.getName(entity) orelse "", name)) return entity;
        }
        return null_entity;
    }

    /// One frame of every glide. True when something moved.
    pub fn step(self: *View) bool {
        var moved = false;
        for (self.areas.values()) |area| {
            if (area.x.step()) moved = true;
            if (area.y.step()) moved = true;
        }
        for (self.lists.values()) |list| {
            if (list.scroll.step()) moved = true;
        }
        if (self.popup) |*open| if (open.scroll.step()) {
            moved = true;
        };
        if (moved) self.touch();
        return moved;
    }
};

/// Where a list's rows are, in pixels at 1080p from the top of the first: what
/// the input needs to walk and scroll by, as the last layout found it.
pub const Geometry = struct {
    count: usize = 0,
    /// Cells side by side.
    across: usize = 1,
    /// From one line's top to the next line's.
    pitch: f64 = 0,
    line_height: f64 = 0,

    pub fn lineOf(self: Geometry, position: usize) usize {
        return position / @max(self.across, 1);
    }
};

/// What a list's template was read in: the screen's world and its strings.
pub const TemplateSeen = struct { world: u64, environment: u64 };

/// One list of a screen.
pub const ListView = struct {
    allocator: std.mem.Allocator,
    /// The rows it shows, by their place in the table, in the order shown.
    order: std.ArrayList(u32) = .empty,
    /// What the order was made from; 0 is nothing yet.
    order_key: u64 = 0,
    /// Moves when the rows shown, or their order, change.
    order_revision: u32 = 0,
    selected: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    scroll: Scroll = .{},
    /// The column pressed in the header (`price`, `-price`); empty is the list's
    /// own sort.
    sort: [components.ui_list_mod.max_value_len + 2]u8 = @splat(0),
    sort_len: u8 = 0,
    /// What the list's own sort says now: `{Order.value}` is what the drop-down
    /// `Order` holds.
    given_sort: [components.ui_list_mod.max_value_len + 2]u8 = @splat(0),
    given_sort_len: u8 = 0,
    /// The row at the top of what is seen and how far past its top the list is
    /// scrolled: what keeps a person's place when rows come in above it.
    anchor: u32 = 0,
    anchor_by: f64 = 0,
    /// The order changed since the anchor was used.
    is_adrift: bool = false,
    /// The list is at its end and stays there (`List.follow`).
    follows: bool = true,
    /// The row that is to come into sight, by its identity; 0 for none.
    wanted: u32 = 0,
    /// Where the row with the focus was: when it goes, the one there takes over.
    focus_position: usize = 0,
    /// The row pressed last: where a press with Shift begins.
    pressed_row: u32 = 0,
    geometry: Geometry = .{},
    /// The template and what it hashes to.
    template: Entity = null_entity,
    template_hash: u64 = 0,
    template_seen: ?TemplateSeen = null,
    /// A row of it says its own place, so a row above it that goes changes it.
    uses_index: bool = false,
    /// Something in it moves.
    moves: bool = false,
    /// There is a list in it, so a row shows what another table holds.
    has_inner: bool = false,

    pub fn deinit(self: *ListView) void {
        self.order.deinit(self.allocator);
        self.selected.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn getSort(self: *const ListView) []const u8 {
        return self.sort[0..self.sort_len];
    }

    /// What its rows go by: the column that was pressed, else its own sort.
    pub fn sortNow(self: *const ListView) []const u8 {
        return if (self.sort_len != 0) self.getSort() else self.given_sort[0..self.given_sort_len];
    }

    /// The list's own sort says `given` now. Once that is something else than it
    /// was, it goes before a column that was pressed.
    fn giveSort(self: *ListView, given: []const u8) void {
        const said = given[0..@min(given.len, self.given_sort.len)];
        if (std.mem.eql(u8, said, self.given_sort[0..self.given_sort_len])) return;
        @memcpy(self.given_sort[0..said.len], said);
        self.given_sort_len = @intCast(said.len);
        self.sort_len = 0;
    }

    /// `sortBy` for a list that comes sorted already: a press on that column
    /// turns it round.
    pub fn sortFrom(self: *ListView, field: []const u8) void {
        const given = self.given_sort[0..self.given_sort_len];
        const end = std.mem.indexOfScalar(u8, given, ',') orelse given.len;
        const first = std.mem.trim(u8, given[0..end], " \t");
        if (self.sort_len == 0 and std.mem.eql(u8, first, field)) self.sortBy(field);
        self.sortBy(field);
    }

    /// Sort by a column's value, or the other way round when it is already.
    pub fn sortBy(self: *ListView, field: []const u8) void {
        const current = self.getSort();
        const turns = std.mem.eql(u8, current, field);
        const room: usize = @min(field.len, self.sort.len - 2);
        if (turns) {
            std.mem.copyBackwards(u8, self.sort[1..][0..room], field[0..room]);
            self.sort[0] = '-';
            self.sort_len = @intCast(room + 1);
            return;
        }
        @memcpy(self.sort[0..room], field[0..room]);
        self.sort_len = @intCast(room);
    }

    pub fn isSelected(self: *const ListView, row: u32) bool {
        return self.selected.contains(row);
    }

    /// Where the row of this identity is among the rows shown.
    pub fn positionOf(self: *const ListView, set: *const data.Set, row: u32) ?usize {
        if (row == 0) return null;
        for (self.order.items, 0..) |index, position| {
            if (index < set.rows.items.len and set.rows.items[index].identity == row) return position;
        }
        return null;
    }

    /// The row at a place among the rows shown.
    pub fn rowAt(self: *const ListView, set: *const data.Set, position: usize) ?*const data.Row {
        if (position >= self.order.items.len) return null;
        const index = self.order.items[position];
        return if (index < set.rows.items.len) &set.rows.items[index] else null;
    }

    /// Filter and sort again when the table, the filter's values or the sort are
    /// not what the order was made from. True when it was.
    pub fn sync(
        self: *ListView,
        set: ?*const data.Set,
        list: *const components.List,
        scope: *const words.Scope,
    ) error{OutOfMemory}!bool {
        // Eight clauses of one value each: a filter never needs more than this.
        var buffer: [conditions.max_clauses * words.value_room]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const filter = try conditions.Filter.of(fixed.allocator(), list.getFilter(), scope);
        var said: [words.value_room]u8 = undefined;
        self.giveSort(words.into(&said, list.getSort(), scope));
        const sort = self.sortNow();
        const key = keyOf(set, &filter, sort);
        if (key == self.order_key) return false;
        const sorts = list_order.Sorts.of(sort);
        const rows: []const data.Row = if (set) |found| found.rows.items else &.{};
        try list_order.arrange(self.allocator, rows, &filter, sorts.slice(), &self.order);
        self.order_key = key;
        self.order_revision +%= 1;
        self.is_adrift = true;
        try self.forgetGone(rows);
        return true;
    }

    fn keyOf(set: ?*const data.Set, filter: *const conditions.Filter, sort: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(1);
        if (set) |found| {
            hasher.update(std.mem.asBytes(&@intFromPtr(found)));
            hasher.update(std.mem.asBytes(&found.revision));
        }
        for (filter.clauses[0..filter.count]) |clause| {
            hashText(&hasher, clause.name);
            hasher.update(&.{@backingInt(clause.compare)});
            hashValue(&hasher, clause.against);
        }
        hashText(&hasher, sort);
        return @max(hasher.final(), 1);
    }

    /// A chosen row that left the table is chosen no more.
    fn forgetGone(self: *ListView, rows: []const data.Row) error{OutOfMemory}!void {
        if (self.selected.count() == 0) return;
        var here: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer here.deinit(self.allocator);
        try here.ensureTotalCapacity(self.allocator, @intCast(rows.len));
        for (rows) |*row| here.putAssumeCapacity(row.identity, {});
        var next: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        errdefer next.deinit(self.allocator);
        for (self.selected.keys()) |wanted| if (here.contains(wanted)) try next.put(self.allocator, wanted, {});
        self.selected.deinit(self.allocator);
        self.selected = next;
    }
};

/// **The names a screen's widgets read from the game**, found once: a layout is
/// made again when one of their values has changed, and only then.
pub const OutsideNames = struct {
    names: std.ArrayList([]const u8) = .empty,
    /// What they were found in: the world's `write_revision` and the strings.
    seen: ?struct { world: u64, environment: u64 } = null,

    fn deinit(self: *OutsideNames, allocator: std.mem.Allocator) void {
        for (self.names.items) |name| allocator.free(name);
        self.names.deinit(allocator);
    }

    /// Where a screen's names are, and who answers to them.
    pub const Asked = struct {
        world: *const World,
        outside: ?words.Outside,
        strings: ?*const strings_mod.Table = null,
        /// Moves when the strings do.
        environment: u64 = 0,
    };

    /// Everything they say now, as one number.
    pub fn hash(self: *OutsideNames, allocator: std.mem.Allocator, asked: Asked) error{OutOfMemory}!u64 {
        const asks = asked.outside orelse return 0;
        const seen = self.seen;
        if (seen == null or seen.?.world != asked.world.write_revision or seen.?.environment != asked.environment) try self.find(allocator, asked);
        if (self.names.items.len == 0) return 0;
        var hasher = std.hash.Wyhash.init(2);
        for (self.names.items) |name| {
            var buffer: [words.value_room]u8 = undefined;
            hashValue(&hasher, asks.find(name, &buffer) orelse .none);
        }
        return hasher.final();
    }

    fn find(self: *OutsideNames, allocator: std.mem.Allocator, asked: Asked) error{OutOfMemory}!void {
        for (self.names.items) |name| allocator.free(name);
        self.names.clearRetainingCapacity();
        self.seen = null;
        var collector = Collector{ .allocator = allocator, .names = &self.names, .strings = asked.strings };
        const world = asked.world;
        inline for (widget_types) |Widget| {
            for (world.entitiesWith(Widget)) |entity| {
                const widget = world.getComponent(entity, Widget) orelse continue;
                forEachLineOf(Widget, widget, &collector, Collector.line);
            }
        }
        if (collector.failed) return error.OutOfMemory;
        self.seen = .{ .world = world.write_revision, .environment = asked.environment };
    }
};

const Collector = struct {
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    strings: ?*const strings_mod.Table = null,
    failed: bool = false,

    /// Keep every name of a line that is not its row's.
    fn line(self: *Collector, text: []const u8) void {
        components.variables_mod.forEachBinding(strings_mod.spoken(self.strings, text), self, add);
    }

    fn add(self: *Collector, written: []const u8) void {
        const name = words.Name.of(written).name;
        if (words.isSum(name)) {
            var terms = words.Terms.of(name);
            while (terms.next()) |term| if (term.number() == null) self.keep(term.text);
        }
        self.keep(name);
    }

    fn keep(self: *Collector, name: []const u8) void {
        if (words.isOfRow(name)) return;
        for (self.names.items) |known| if (std.mem.eql(u8, known, name)) return;
        const owned = self.allocator.dupe(u8, name) catch {
            self.failed = true;
            return;
        };
        self.names.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            self.failed = true;
        };
    }
};

/// Every component a line of which may hold a `{name}`.
const widget_types = .{
    components.Panel,
    components.Text,
    components.Button,
    components.Image,
    components.Bar,
    components.List,
    components.TextField,
    components.Slider,
    components.Toggle,
    components.Tabs,
    components.Dropdown,
    components.ShowWhen,
    components.Tooltip,
    components.ContextMenu,
    components.Draggable,
    components.DropSlot,
    components.Window,
    components.Motion,
    components.ModelView,
};

/// Call `found` with every line of a widget that a `{name}` means something in.
pub fn forEachLine(world: *const World, entity: Entity, context: anytype, comptime found: fn (@TypeOf(context), []const u8) void) void {
    inline for (widget_types) |Widget| {
        if (world.getComponent(entity, Widget)) |widget| forEachLineOf(Widget, widget, context, found);
    }
}

fn forEachLineOf(comptime Widget: type, widget: *const Widget, context: anytype, comptime found: fn (@TypeOf(context), []const u8) void) void {
    switch (Widget) {
        components.Panel => for ([_][]const u8{ widget.getColor(), widget.getBorderColor(), widget.getStyle(), widget.getImage() }) |text| found(context, text),
        components.Text => for ([_][]const u8{ widget.getTemplate(), widget.getColor(), widget.getStyle() }) |text| found(context, text),
        components.Button => for ([_][]const u8{ widget.getLabel(), widget.getColor(), widget.getTextColor(), widget.getStyle(), widget.getIcon() }) |text| found(context, text),
        components.Image => for ([_][]const u8{ widget.getTexture(), widget.getTint() }) |text| found(context, text),
        components.Bar => for ([_][]const u8{ widget.getSource(), widget.getMaxSource(), widget.getColor(), widget.getFillColor(), widget.getStyle() }) |text| found(context, text),
        components.List => {
            found(context, widget.getFilter());
            found(context, widget.getSort());
            found(context, widget.getEmptyText());
            for (widget.getColumns()) |*column| {
                found(context, column.getTitle());
                found(context, column.getValue());
            }
        },
        components.TextField => for ([_][]const u8{ widget.getPlaceholder(), widget.getText(), widget.getStyle(), widget.getColor(), widget.getTextColor() }) |text| found(context, text),
        components.Slider => {
            boundLine(widget.getBind(), context, found);
            for ([_][]const u8{ widget.getStyle(), widget.getColor() }) |text| found(context, text);
        },
        components.Toggle => {
            boundLine(widget.getBind(), context, found);
            for ([_][]const u8{ widget.getLabel(), widget.getStyle(), widget.getTextColor() }) |text| found(context, text);
        },
        components.Tabs => {
            boundLine(widget.getBind(), context, found);
            found(context, widget.getStyle());
            for (widget.getTabs()) |*tab| {
                for ([_][]const u8{ tab.getLabel(), tab.getIcon(), tab.getWhen() }) |text| found(context, text);
            }
        },
        components.Dropdown => {
            boundLine(widget.getBind(), context, found);
            for ([_][]const u8{ widget.getPlaceholder(), widget.getItemLabel(), widget.getItemValue(), widget.getStyle() }) |text| found(context, text);
            for (widget.getOptions()) |*option| found(context, option.getLabel());
        },
        components.ShowWhen => found(context, widget.getWhen()),
        components.Tooltip => {
            // The names of its row are told apart by whoever reads them: `{link}` and
            // `{other.damage}` are nobody else's.
            for ([_][]const u8{ widget.getText(), widget.getWhere(), widget.getCompareWhere(), widget.getCompareTitle() }) |text| found(context, text);
        },
        components.ContextMenu => {
            found(context, widget.getTitle());
            for (widget.getOptions()) |*option| {
                for ([_][]const u8{ option.getLabel(), option.getIcon(), option.getWhen() }) |text| found(context, text);
            }
        },
        components.Draggable => for ([_][]const u8{ widget.getWhen(), widget.getValue() }) |text| found(context, text),
        components.DropSlot => for ([_][]const u8{ widget.getAccepts(), widget.getMost() }) |text| found(context, text),
        components.Window => found(context, widget.getTitle()),
        components.Motion => for (widget.getMoves()) |*move| {
            found(context, move.getWhen());
            found(context, move.getOf());
        },
        components.ModelView => {
            boundLine(widget.getBind(), context, found);
            for ([_][]const u8{ widget.getModel(), widget.getEntity(), widget.getClip() }) |text| found(context, text);
        },
        else => comptime unreachable,
    }
}

/// What a widget is bound to, as a line that shows it.
fn boundLine(bind: []const u8, context: anytype, comptime found: fn (@TypeOf(context), []const u8) void) void {
    if (bind.len == 0) return;
    var buffer: [components.ui_common.max_source_len + 3]u8 = undefined;
    found(context, std.fmt.bufPrint(&buffer, "{{{s}}}", .{bind}) catch return);
}

/// What a widget and everything under it hash to: the same number is the same
/// template.
pub fn hashTree(world: *const World, entity: Entity, hasher: *std.hash.Wyhash, depth: usize) void {
    if (depth > 16) return;
    hasher.update(std.mem.asBytes(&entity));
    hashText(hasher, world.getName(entity) orelse "");
    inline for (widget_types) |Widget| {
        if (world.getComponent(entity, Widget)) |widget| hasher.update(std.mem.asBytes(widget));
    }
    const children = world.getChildren(entity) orelse return;
    for (children) |child| hashTree(world, child, hasher, depth + 1);
}

fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(std.mem.asBytes(&text.len));
    hasher.update(text);
}

fn hashValue(hasher: *std.hash.Wyhash, value: data.Value) void {
    hasher.update(&.{@backingInt(std.meta.activeTag(value))});
    switch (value) {
        .none => {},
        .boolean => |flag| hasher.update(&.{@intFromBool(flag)}),
        .number => |number| hasher.update(std.mem.asBytes(&number)),
        .text => |text| hashText(hasher, text),
    }
}

test {
    _ = @import("view_tests.zig");
}
