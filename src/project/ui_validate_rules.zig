//! **What a list, a condition or a `{name}` on a screen gets wrong** (docs/UI.md ->
//! "Lists", "Shown when", "Bindings"): `ui_validate.zig` asks for every screen file.
//!
//! None of these stops a screen from loading. Each shows as something a person
//! hunts for: a list with nothing in it, a button that never comes, `{pirce}` on
//! the glass. So every message names the widget, the word that is wrong and what
//! would be right there.
//!
//! What only the running game knows is let be: a table a script fills
//! (`zigame.ui.set_items`) has whatever values the script gives it.
const std = @import("std");
const api = @import("../ops/api.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const field_access = @import("../ecs/field_access.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const bindings = @import("../ui/bindings.zig");
const conditions = @import("../ui/conditions.zig");
const data = @import("../ui/data.zig");
const data_json = @import("../ui/data_json.zig");
const data_source = @import("../ui/data_source.zig");
const keyboard = @import("../ui/keyboard.zig");
const layout = @import("../ui/layout.zig");
const list_layout = @import("../ui/list_layout.zig");
const list_order = @import("../ui/list_order.zig");
const stack = @import("../ui/stack.zig");
const strings_mod = @import("../ui/strings.zig");
const theme_mod = @import("../ui/theme.zig");
const text_rules = @import("../ui/text_rules.zig");
const values = @import("../ui/values.zig");
const words = @import("../ui/words.zig");
const ui_validate = @import("ui_validate.zig");
const rich_rules = @import("ui_validate_rich.zig");
const drag_rules = @import("ui_validate_drags.zig");
const list_rules = @import("ui_validate_lists.zig");
const window_rules = @import("ui_validate_windows.zig");
const menu_rules = @import("ui_validate_menus.zig");
const model_rules = @import("ui_validate_models.zig");
const motion_rules = @import("ui_validate_motions.zig");
const quest_rules = @import("ui_validate_quests.zig");
const tip_rules = @import("ui_validate_tips.zig");
const value_rules = @import("ui_validate_values.zig");
const language_rules = @import("ui_validate_languages.zig");
const SpokenNames = @import("spoken_names.zig").SpokenNames;
const Languages = @import("../ui/languages.zig").Languages;
const language_table = @import("../ui/languages.zig").table_name;

const Entity = sparse_set.Entity;
const World = world_mod.World;
const List = components.List;
const TextField = components.TextField;
const Diagnostic = api.Diagnostic;

/// The values a list's rows have, as far as the project's files say.
pub const Known = struct {
    /// Null when only the running game knows them (a script's table).
    names: ?std.StringArrayHashMapUnmanaged(void) = null,
    /// Where the rows are from, for a message.
    from: []const u8 = "",
    /// The rows themselves, when a file holds them.
    rows: []const data.Row = &.{},

    fn has(self: *const Known, name: []const u8) bool {
        const names = self.names orelse return true;
        return names.contains(name);
    }
};

pub const Judge = struct {
    allocator: std.mem.Allocator,
    /// Rows and names read on the way; the caller frees them all at once.
    arena: std.mem.Allocator,
    found: *std.ArrayList(Diagnostic),
    registry: *const registry_mod.ComponentRegistry,
    game: *const World,
    screen: *const World,
    project: *const project_mod.Project,
    /// What the project's other files speak of, read once for all of its screens.
    spoken: *SpokenNames,
    theme: *const theme_mod.Theme,
    path: []const u8,
    strings: ?*const strings_mod.Table = null,
    /// What the game speaks, its own language and those with a file.
    languages: ?*const Languages = null,
    lists: std.AutoArrayHashMapUnmanaged(Entity, Known) = .empty,
    /// What each tooltip is about, and each panel that is one's template.
    tips: std.AutoArrayHashMapUnmanaged(Entity, *tip_rules.About) = .empty,
    templates: std.AutoArrayHashMapUnmanaged(Entity, *tip_rules.About) = .empty,
    /// The tooltip whose line is being judged.
    about: ?*const tip_rules.About = null,
    /// What can be dragged on the project's other screens, once it was asked.
    elsewhere: ?drag_rules.Elsewhere = null,

    pub const Error = error{OutOfMemory};

    pub fn run(self: *Judge) Error!void {
        for (self.screen.entitiesWith(components.Screen)) |entity| {
            const root = self.screen.getComponent(entity, components.Screen).?;
            if (root.interactive != .none and root.captures_input) {
                try self.warn("{s} is interactive and captures input too, which already gives it everything: turn captures_input (and pauses_world) off for a window over the running game", .{self.nameOf(entity, "the Screen")});
            }
            const first = root.getFocus();
            if (first.len == 0) continue;
            const begins = bindings.findByName(self.screen, first) orelse {
                try self.warn("{s} begins on \"{s}\", and no widget of it is called that", .{ self.nameOf(entity, "the Screen"), first });
                continue;
            };
            if (!self.hasStop(begins, 0)) try self.warn("{s} begins on \"{s}\", and the focus stops at nothing there", .{ self.nameOf(entity, "the Screen"), first });
        }
        // What a line is about has to be known before the line is judged: the rows of every
        // list, since one may be in another's row, and what each tooltip is about.
        for (self.screen.entitiesWith(List)) |entity| {
            _ = try self.knownOf(entity, self.screen.getComponent(entity, List).?, self.nameOf(entity, "a List"));
        }
        try tip_rules.collect(self);
        for (self.screen.entitiesWith(List)) |entity| try self.checkList(entity);
        for (self.screen.entitiesWith(components.Panel)) |entity| {
            const panel = self.screen.getComponent(entity, components.Panel).?;
            try self.checkPanel(entity, panel);
            const who = self.nameOf(entity, "a Panel");
            try self.checkLines(who, &.{ panel.getColor(), panel.getBorderColor() }, entity);
            try self.checkEach(who, .style, panel.getStyle(), entity);
            try self.checkEach(who, .picture, panel.getImage(), entity);
        }
        for (self.screen.entitiesWith(components.Image)) |entity| {
            const image = self.screen.getComponent(entity, components.Image).?;
            const who = self.nameOf(entity, "an Image");
            try self.checkEach(who, .picture, image.getTexture(), entity);
            try self.checkLines(who, &.{image.getTint()}, entity);
        }
        for (self.screen.entitiesWith(components.Text)) |entity| {
            const text = self.screen.getComponent(entity, components.Text).?;
            const who = self.nameOf(entity, "a Text");
            try self.checkLines(who, &.{ text.getTemplate(), text.getColor() }, entity);
            try self.checkEach(who, .style, text.getStyle(), entity);
            if (text.rich) try rich_rules.checkMarks(self, who, text.getTemplate(), entity);
        }
        for (self.screen.entitiesWith(components.Button)) |entity| {
            const button = self.screen.getComponent(entity, components.Button).?;
            const who = self.nameOf(entity, "a Button");
            try self.checkLines(who, &.{ button.getLabel(), button.getColor(), button.getTextColor(), button.getIcon() }, entity);
            try self.checkEach(who, .style, button.getStyle(), entity);
            try self.checkEach(who, .picture, button.getIcon(), entity);
            if (button.icon_len != 0 and !words.hasValues(button.getIcon()) and !self.project.exists(button.getIcon())) {
                try self.fail("{s} shows \"{s}\", which is not in the project", .{ who, button.getIcon() });
            }
        }
        for (self.screen.entitiesWith(components.Bar)) |entity| {
            const bar = self.screen.getComponent(entity, components.Bar).?;
            const who = self.nameOf(entity, "a Bar");
            try self.checkLines(who, &.{ bar.getColor(), bar.getFillColor() }, entity);
            try value_rules.checkStyle(self, who, bar.getStyle(), &.{"filled"}, entity);
        }
        for (self.screen.entitiesWith(TextField)) |entity| try self.checkTyped(entity);
        try value_rules.check(self);
        for (self.screen.entitiesWith(components.ShowWhen)) |entity| {
            const shown = self.screen.getComponent(entity, components.ShowWhen).?;
            self.about = self.aboutOf(entity);
            defer self.about = null;
            try self.checkCondition(self.nameOf(entity, "a ShowWhen"), shown.getWhen(), self.rowAround(entity), null);
        }
        try tip_rules.check(self);
        try menu_rules.check(self);
        try drag_rules.check(self);
        try window_rules.check(self);
        try model_rules.check(self);
        try motion_rules.check(self);
        try language_rules.check(self);
        try quest_rules.check(self);
        try self.checkReactions();
    }

    /// Whether the keys and a pad come to `entity` or to something in it.
    fn hasStop(self: *const Judge, entity: Entity, depth: usize) bool {
        if (depth >= layout.max_depth) return false;
        if (stack.takesFocus(self.screen, entity) or self.screen.hasComponent(entity, components.Tooltip)) return true;
        inline for (.{ components.SaveSlots, components.LevelSelect, components.Setting, components.SettingsPage }) |Rows| {
            if (self.screen.hasComponent(entity, Rows)) return true;
        }
        for (self.screen.getChildren(entity) orelse &.{}) |child| if (self.hasStop(child, depth + 1)) return true;
        return false;
    }

    pub fn warn(self: *Judge, comptime format: []const u8, args: anytype) Error!void {
        try ui_validate.add(self.allocator, self.found, .warn, self.path, format, args);
    }

    pub fn fail(self: *Judge, comptime format: []const u8, args: anytype) Error!void {
        try ui_validate.add(self.allocator, self.found, .err, self.path, format, args);
    }

    pub fn nameOf(self: *const Judge, entity: Entity, unnamed: []const u8) []const u8 {
        return self.screen.getName(entity) orelse unnamed;
    }

    // ─── Lists ───────────────────────────────────────────────────────────

    fn checkList(self: *Judge, entity: Entity) Error!void {
        const list = self.screen.getComponent(entity, List).?;
        const who = self.nameOf(entity, "a List");
        const known = try self.knownOf(entity, list, who);

        var template: ?Entity = null;
        for (self.screen.getChildren(entity) orelse &.{}) |child| {
            if (layout.kindOf(self.screen, child) == null) continue;
            if (template) |first| {
                try self.warn("{s} is under {s}, and only the first thing there, {s}, is drawn, once for every row: put both in one Panel", .{ self.nameOf(child, "a widget"), who, self.nameOf(first, "a widget") });
                break;
            }
            template = child;
        }
        if (template == null and list.layout != .table) {
            try self.fail("{s} has nothing under it to draw a row with: its first child is the row, with {{item.name}} for the row's values", .{who});
        }
        if (list.layout == .table and list.column_count == 0) {
            try self.warn("{s} is a table with no columns, so its rows show nothing", .{who});
        }
        for (list.getColumns()) |*column| {
            const value = column.getValue();
            if (value.len == 0) {
                try self.warn("{s}: the column \"{s}\" has no value to show (price, or {{item.price:,}} gold)", .{ who, column.getTitle() });
            } else if (words.hasValues(value)) {
                try self.checkLine(who, value, known);
            } else {
                try self.checkValue(who, value, known);
            }
        }
        // An item in what the list says of itself is of the row it stands in.
        self.about = self.aboutOf(entity);
        defer self.about = null;
        const around = self.rowOf(entity);
        if (words.hasValues(list.getSort())) {
            try self.checkLine(who, list.getSort(), around);
        } else {
            const sorts = list_order.Sorts.of(list.getSort());
            for (sorts.slice()) |sort| try self.checkValue(who, sort.field, known);
        }
        try self.checkCondition(who, list.getFilter(), around, known);
        try self.checkLine(who, list.getEmptyText(), around);
        try list_rules.check(self, entity, who, list);
    }

    /// What `list`'s rows hold, read once; what is wrong with where they come
    /// from is said the first time.
    fn knownOf(self: *Judge, entity: Entity, list: *const List, who: []const u8) Error!*const Known {
        const entry = try self.lists.getOrPut(self.arena, entity);
        if (!entry.found_existing) entry.value_ptr.* = try self.readKnown(list.getItems(), who);
        return entry.value_ptr;
    }

    pub fn readKnown(self: *Judge, items: []const u8, who: []const u8) Error!Known {
        if (items.len == 0) {
            try self.warn("{s} lists nothing: name a table in items (one a script sets with zigame.ui.set_items, data/shop.json, or Player/Inventory.items)", .{who});
            return .{};
        }
        if (data_json.isFile(items)) return self.readFile(items, who);
        if (std.mem.eql(u8, items, language_table)) {
            var known = Known{ .names = .empty, .from = items };
            for ([_][]const u8{ "id", "name" }) |name| try known.names.?.put(self.arena, name, {});
            return known;
        }
        const address = data_source.Address.of(items) orelse return .{};
        if (data_source.missing(self.game, self.registry, address)) |miss| switch (miss) {
            .component => {
                try self.fail("{s} lists \"{s}\", and there is no component called \"{s}\"", .{ who, items, address.component });
                return .{};
            },
            .table => {
                const meta = self.registry.getMetaByName(address.component).?;
                try self.fail("{s} lists \"{s}\", and {s} has no table \"{s}\"{s}", .{ who, items, meta.name, address.table, try self.tablesOf(meta) });
                return .{};
            },
            // It may be spawned while the game runs.
            .entity => try self.warn("{s} lists \"{s}\", and nothing in the open scene is called \"{s}\"", .{ who, items, address.entity }),
        };
        var known = Known{ .names = .empty, .from = items };
        for (try data_source.names(self.arena, self.registry, address) orelse &.{}) |name| try known.names.?.put(self.arena, name, {});
        return known;
    }

    fn readFile(self: *Judge, items: []const u8, who: []const u8) Error!Known {
        const address = data_json.Address.of(items);
        const bytes = self.project.readFile(self.arena, address.path, data_json.max_file_bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.fail("{s} lists \"{s}\", and {s} {s}", .{ who, items, address.path, if (self.project.exists(address.path)) "could not be read" else "is not in the project" });
            return .{};
        };
        const rows = data_json.read(self.arena, bytes, address.member) catch |err| {
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotJson => try self.fail("{s} lists \"{s}\", which is not JSON", .{ who, items }),
                error.NoRows => try self.fail("{s} lists \"{s}\", which holds no rows: a list of objects, or an object with one in it", .{ who, items }),
                error.NoMember => try self.fail("{s} lists \"{s}\", and {s} has no \"{s}\" in it", .{ who, items, address.path, address.member }),
                error.TooManyRows => try self.fail("{s} lists \"{s}\", which holds more rows than a list can", .{ who, items }),
            }
            return .{};
        };
        // An empty file says nothing about what its rows will have.
        if (rows.len == 0) return .{};
        var known = Known{ .names = .empty, .from = address.path };
        for (rows) |row| for (row) |*field| try known.names.?.put(self.arena, field.name, {});
        var set = data.Set.init(self.arena);
        set.replace(rows) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return known,
        };
        known.rows = set.rows.items;
        return known;
    }

    fn tablesOf(self: *Judge, meta: *const @import("../ecs/component_meta.zig").ComponentMeta) Error![]const u8 {
        if (meta.rows.len == 0) return " (it has none)";
        var text: std.ArrayList(u8) = .empty;
        for (meta.rows, 0..) |*table, index| try text.print(self.arena, "{s}{s}", .{ if (index == 0) " (it has: " else ", ", table.name });
        try text.append(self.arena, ')');
        return text.items;
    }

    /// The rows of the list `entity` is part of, or of the tooltip it is in the template
    /// of; null when it is part of none.
    pub fn rowAround(self: *Judge, entity: Entity) ?*const Known {
        var at = entity;
        for (0..64) |_| {
            if (self.templates.get(at)) |about| return about.row;
            at = self.screen.getParent(at) orelse return null;
            if (self.lists.getPtr(at)) |known| return known;
        }
        return null;
    }

    /// The rows a line of `entity` is about: of the tooltip being judged, else of what
    /// it is in.
    fn rowOf(self: *Judge, entity: Entity) ?*const Known {
        return if (self.about) |about| about.row else self.rowAround(entity);
    }

    /// The tooltip whose template `entity` is part of.
    fn aboutOf(self: *const Judge, entity: Entity) ?*const tip_rules.About {
        var at = entity;
        for (0..64) |_| {
            if (self.templates.get(at)) |about| return about;
            at = self.screen.getParent(at) orelse return null;
        }
        return null;
    }

    /// Which row of a table a tooltip wants: names of `known` on the left, and on the
    /// right what the tooltip is about.
    pub fn checkRowWanted(self: *Judge, who: []const u8, line: []const u8, about: *const tip_rules.About, known: *const Known) Error!void {
        const outer = self.about;
        self.about = about;
        defer self.about = outer;
        var parts = std.mem.splitScalar(u8, line, ';');
        while (parts.next()) |part| {
            const clause = conditions.Clause.of(part);
            if (clause.left.len == 0) continue;
            if (clause.compare == .is or clause.right.len == 0) {
                try self.warn("{s} looks for a row where \"{s}\": a value of the row, a comparison and what it is held against, like id = {{item.id}}", .{ who, std.mem.trim(u8, part, " \t") });
                continue;
            }
            if (!words.hasValues(clause.left)) try self.checkValue(who, clause.left, known);
            try self.checkLine(who, clause.right, about.row);
        }
    }

    fn checkPanel(self: *Judge, entity: Entity, panel: *const components.Panel) Error!void {
        const who = self.nameOf(entity, "a Panel");
        if (panel.scroll.isVertical() and panel.height_mode == .fit) try self.warn("{s} scrolls and is as tall as what is in it (height_mode fit), so it never has to: give it a height", .{who});
        if (panel.scroll.isHorizontal() and panel.width_mode == .fit) try self.warn("{s} scrolls and is as wide as what is in it (width_mode fit), so it never has to: give it a width", .{who});
        if (panel.scroll != .none and list_layout.listAround(self.screen, entity) != null) try self.warn("{s} scrolls in a list's row, and the one of every row would scroll with it: leave scroll out, and let the row be as tall as what is in it (height_mode fit)", .{who});
    }

    fn checkTyped(self: *Judge, entity: Entity) Error!void {
        const field = self.screen.getComponent(entity, TextField).?;
        const who = self.nameOf(entity, "a TextField");
        try self.checkLines(who, &.{ field.getText(), field.getPlaceholder(), field.getColor(), field.getTextColor() }, entity);
        try self.checkEach(who, .style, field.getStyle(), entity);
        const pattern = field.getPattern();
        if (text_rules.problem(pattern)) |problem| {
            try self.warn("{s}'s pattern \"{s}\" {s}, so whatever is typed counts as right", .{ who, pattern, problem });
        } else if (field.max_length > 0 and text_rules.shortest(pattern) > field.max_length) {
            try self.warn("{s}'s pattern \"{s}\" asks for {d} letters or more and its max_length lets {d} in, so nothing that is typed is ever right", .{ who, pattern, text_rules.shortest(pattern), field.max_length });
        }
        if (self.rowAround(entity) != null) {
            try self.warn("{s} is in a list's row, where nobody can type in it: put one field beside the list, for the row that is chosen", .{who});
        }
    }

    // ─── Conditions ──────────────────────────────────────────────────────

    /// A "Shown when" line; `row` is what an item in it is of. With `filtered` it is a
    /// filter, and those are the rows that go through it.
    pub fn checkCondition(self: *Judge, who: []const u8, line: []const u8, row: ?*const Known, filtered: ?*const Known) Error!void {
        if (line.len == 0) return;
        var given: usize = 0;
        var parts = std.mem.splitScalar(u8, line, ';');
        while (parts.next()) |part| {
            if (std.mem.trim(u8, part, " \t").len == 0) continue;
            given += 1;
            const clause = conditions.Clause.of(part);
            if (clause.left.len == 0 or (clause.compare != .is and clause.right.len == 0)) {
                try self.warn("{s} asks \"{s}\", which holds something against nothing", .{ who, std.mem.trim(u8, part, " \t") });
                continue;
            }
            for ([_][]const u8{ " and ", " or ", "&&", "||" }) |joined| {
                if (std.mem.indexOf(u8, part, joined) == null) continue;
                try self.warn("{s} asks \"{s}\": clauses that must all hold go between ; and there is no \"or\" (two widgets, each with a line of its own, say that)", .{ who, line });
                return;
            }
            if (filtered) |known| {
                // On the left of a filter a bare name is a value of the row; with no
                // comparison it is a word to look for.
                if (words.hasValues(clause.left)) {
                    try self.checkLine(who, clause.left, row);
                } else if (clause.compare != .is) {
                    try self.checkValue(who, clause.left, known);
                }
            } else if (words.hasValues(clause.left)) {
                try self.checkLine(who, clause.left, row);
            } else {
                try self.warn("{s} asks about the word \"{s}\", which is always the same: {{{s}}} is the value called that", .{ who, clause.left, clause.left });
            }
            try self.checkLine(who, clause.right, row);
        }
        if (given > conditions.max_clauses) {
            try self.warn("{s} asks {d} things at once, and only the first {d} are asked", .{ who, given, conditions.max_clauses });
        }
    }

    // ─── Pictures and styles a row names ─────────────────────────────────

    const Named = enum { picture, model, style };

    /// A picture, a 3D model or a style with a value in it (`{item.icon}`): there is no one
    /// file to look for, so every row of a data file is asked, and the first one
    /// that names nothing is told. A line without a value is `ui_validate.zig`'s.
    pub fn checkEach(self: *Judge, who: []const u8, what: Named, line: []const u8, entity: Entity) Error!void {
        if (!words.hasValues(line)) return;
        const row = self.rowOf(entity);
        try self.checkLines(who, &.{line}, entity);
        const known = row orelse return;
        var asked: std.StringHashMapUnmanaged(bool) = .empty;
        var first: ?struct { name: []const u8, row: usize } = null;
        var missing: usize = 0;
        for (known.rows, 0..) |*of_file, index| {
            const scope = words.Scope{ .row = of_file, .index = index };
            if (words.lacks(line, &scope)) continue;
            var buffer: [words.value_room]u8 = undefined;
            const name = words.into(&buffer, line, &scope);
            // A name still in it is the running game's to say.
            if (words.hasValues(name)) continue;
            const answer = try asked.getOrPut(self.arena, name);
            if (!answer.found_existing) {
                answer.key_ptr.* = try self.arena.dupe(u8, name);
                answer.value_ptr.* = switch (what) {
                    .picture => self.project.exists(name),
                    .model => self.hasModel(name),
                    .style => self.theme.style(name) != null,
                };
            }
            if (answer.value_ptr.*) continue;
            missing += 1;
            if (first == null) first = .{ .name = answer.key_ptr.*, .row = index + 1 };
        }
        const told = first orelse return;
        const others = if (missing == 1) "" else try std.fmt.allocPrint(self.arena, ", nor what {d} other row{s}", .{ missing - 1, if (missing == 2) " names" else "s name" });
        switch (what) {
            .picture, .model => try self.fail("{s} shows \"{s}\", and \"{s}\" in row {d} of {s} is not in the project{s}", .{ who, line, told.name, told.row, known.from, others }),
            .style => try self.warn("{s} names style \"{s}\", and the theme has no \"{s}\", which row {d} of {s} names{s} (project.json theme.styles)", .{ who, line, told.name, told.row, known.from, others }),
        }
    }

    /// Whether a widget that is given this for its `model` has one to show: a shape of the
    /// engine's, or a file.
    fn hasModel(self: *const Judge, name: []const u8) bool {
        if (components.mesh_renderer_mod.isPrimitiveMesh(name)) return true;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, asset_path.parseRef(name).path) orelse return false;
        return asset_path.kindOf(path) == .gltf and !asset_path.escapesProject(path) and self.project.exists(path);
    }

    // ─── Names ───────────────────────────────────────────────────────────

    pub fn checkLines(self: *Judge, who: []const u8, lines: []const []const u8, entity: Entity) Error!void {
        const row = self.rowOf(entity);
        const outer = self.about;
        self.about = outer orelse self.aboutOf(entity);
        defer self.about = outer;
        for (lines) |line| try self.checkLine(who, line, row);
    }

    /// Every `{name}` and `{name:format}` of a line.
    pub fn checkLine(self: *Judge, who: []const u8, line: []const u8, row: ?*const Known) Error!void {
        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, index, '{')) |open| {
            if (open + 1 < line.len and line[open + 1] == '{') {
                index = open + 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, line, open + 1, '}') orelse
                return self.warn("{s} says \"{s}\", where a {{ is never closed ({{{{ writes one)", .{ who, line });
            index = close + 1;
            const said = words.Name.of(line[open + 1 .. close]);
            if (words.Format.of(said.format) == null) {
                try self.warn("{s} writes {{{s}:{s}}}, and there is no way of writing called \"{s}\": + a sign, \",\" thousands, .2 decimals, % a share, k short, clock, @ a key, rich", .{ who, said.name, said.format, said.format });
            }
            try self.checkName(who, said.name, row);
        }
    }

    pub fn checkName(self: *Judge, who: []const u8, name: []const u8, row: ?*const Known) Error!void {
        if (words.isSum(name)) {
            var terms = words.Terms.of(name);
            while (terms.next()) |term| if (term.number() == null) try self.checkName(who, term.text, row);
            return;
        }
        if (words.isOfRow(name)) {
            const known = row orelse return self.warn("{s} shows {{{s}}}, and only what is under a List has an item", .{ who, name });
            if (std.mem.startsWith(u8, name, "item.")) try self.checkValue(who, name["item.".len..], known);
            return;
        }
        if (try drag_rules.checkName(self, who, name)) return;
        if (try quest_rules.checkName(self, who, name)) return;
        if (bindings.isHostName(name)) return;
        if (try tip_rules.checkName(self, who, name)) return;
        if (std.mem.startsWith(u8, name, values.shared_prefix)) return value_rules.checkShared(self, who, name);
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return self.checkVariable(who, name);
        if (bindings.findByName(self.screen, name[0..dot])) |entity| {
            if (self.screen.getComponent(entity, List)) |list| return self.checkListName(who, name, dot, entity, list);
            if (self.screen.hasComponent(entity, TextField)) return self.checkTypedName(who, name, name[dot + 1 ..]);
            if (value_rules.isHolder(self, entity)) return value_rules.checkOwnNames(self, who, name, name[dot + 1 ..], entity);
        }
        try self.checkField(who, name);
    }

    /// A `Bar.source` that is one name only a screen knows: a row's, a list's, another
    /// widget's, the screen's own or the host's. False when it is none of those and is still to be
    /// judged.
    pub fn checkOwnName(self: *Judge, who: []const u8, source: []const u8, entity: Entity) Error!bool {
        if (source.len < 3 or source[0] != '{' or source[source.len - 1] != '}') return false;
        const name = words.Name.of(source[1 .. source.len - 1]).name;
        if (words.isSum(name)) {
            try self.checkName(who, name, self.rowAround(entity));
            return true;
        }
        const dot = std.mem.indexOfScalar(u8, name, '.');
        const widget = if (dot) |at| bindings.findByName(self.screen, name[0..at]) else null;
        const is_widget = if (widget) |found| self.screen.hasComponent(found, List) or self.screen.hasComponent(found, TextField) or value_rules.isHolder(self, found) else false;
        const is_shared = std.mem.startsWith(u8, name, values.shared_prefix);
        if (!words.isOfRow(name) and !bindings.isHostName(name) and !is_widget and !is_shared) return false;
        try self.checkName(who, name, self.rowAround(entity));
        return true;
    }

    /// A value of a list's rows, by its bare name.
    pub fn checkValue(self: *Judge, who: []const u8, name: []const u8, known: *const Known) Error!void {
        if (known.has(name)) return;
        var text: std.ArrayList(u8) = .empty;
        const names = known.names.?.keys();
        for (names[0..@min(names.len, 12)], 0..) |candidate, index| try text.print(self.arena, "{s}{s}", .{ if (index == 0) "" else ", ", candidate });
        if (names.len > 12) try text.appendSlice(self.arena, ", ...");
        try self.warn("{s} asks for \"{s}\" of a row, and no row of {s} has one (they have: {s})", .{ who, name, known.from, text.items });
    }

    fn checkListName(self: *Judge, who: []const u8, name: []const u8, dot: usize, entity: Entity, list: *const List) Error!void {
        const asked = name[dot + 1 ..];
        if (list_layout.listAround(self.screen, entity)) |around| {
            return self.warn("{s} shows {{{s}}}, and {s} is in a row of {s}: there is one for every row, and it says nothing of itself", .{ who, name, name[0..dot], self.nameOf(around, "a List") });
        }
        for ([_][]const u8{ "count", "chosen", "selected" }) |known| {
            if (std.mem.eql(u8, asked, known)) return;
        }
        if (std.mem.startsWith(u8, asked, "selected.")) {
            const known = try self.knownOf(entity, list, name[0..dot]);
            return self.checkValue(who, asked["selected.".len..], known);
        }
        try self.warn("{s} shows {{{s}}}, and a list says count, chosen, selected and selected.<value>", .{ who, name });
    }

    fn checkTypedName(self: *Judge, who: []const u8, name: []const u8, asked: []const u8) Error!void {
        for ([_][]const u8{ "value", "length", "valid" }) |known| {
            if (std.mem.eql(u8, asked, known)) return;
        }
        try self.warn("{s} shows {{{s}}}, and a field that is typed in says value, length and valid", .{ who, name });
    }

    /// `Component.field` or `Name/Component.field`.
    fn checkField(self: *Judge, who: []const u8, name: []const u8) Error!void {
        var rest = name;
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            if (bindings.findByName(self.game, rest[0..slash]) == null) {
                try self.warn("{s} shows {{{s}}}, and nothing in the open scene is called \"{s}\"", .{ who, name, rest[0..slash] });
            }
            rest = rest[slash + 1 ..];
        }
        const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return self.warn("{s} shows {{{s}}}, which is no variable and no Component.field", .{ who, name });
        const meta = self.registry.getMetaByName(rest[0..dot]) orelse
            return self.warn("{s} shows {{{s}}}, and there is no component or list called \"{s}\"", .{ who, name, rest[0..dot] });
        const field = meta.field(rest[dot + 1 ..]) orelse
            return self.warn("{s} shows {{{s}}}, and {s} has no field \"{s}\"", .{ who, name, meta.name, rest[dot + 1 ..] });
        switch (field.field_type) {
            .float, .int, .bool, .string, .enum_field => {},
            else => try self.warn("{s} shows {{{s}}}, which is no number and no word", .{ who, name }),
        }
    }

    /// A variable the open scene declares, or one some script or scene of the
    /// project speaks of: it may be made while the game runs.
    fn checkVariable(self: *Judge, who: []const u8, name: []const u8) Error!void {
        if (components.variables_mod.tableConst(self.game)) |table| {
            if (table.get(name) != null) return;
        }
        if (try self.isSpokenOf(name)) return;
        try self.warn("{s} shows {{{s}}}, and no scene or script has a variable called that, so it stays as written", .{ who, name });
    }

    /// Whether a script, a scene or a prefab of the project has it in quotes.
    pub fn isSpokenOf(self: *Judge, name: []const u8) Error!bool {
        return self.spoken.has(name);
    }

    // ─── Reactions ───────────────────────────────────────────────────────

    /// `{item.id}` in what a row does: a value the list's rows have.
    fn checkReactions(self: *Judge) Error!void {
        for (self.registry.allMetas()) |*meta| {
            const table = meta.rowTable(components.reactions.table_name) orelse continue;
            if (table.stride != @sizeOf(components.Reaction)) continue;
            const store = self.screen.getStore(meta.type_id) orelse continue;
            for (store.entities()) |entity| {
                const known = self.lists.getPtr(entity) orelse self.rowAround(entity);
                const ptr = self.screen.getComponentByMeta(entity, meta) orelse continue;
                for (0..field_access.rowCount(ptr, table)) |index| {
                    var row: components.Reaction = .{};
                    @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                    const who = self.nameOf(entity, meta.name);
                    for ([_][]const u8{ row.getTarget(), row.getValue() }) |line| try self.checkItemNames(who, line, known);
                    try self.checkSaid(who, &row, known);
                    try self.checkTypingRow(who, &row);
                    try self.checkEmitRow(who, entity, &row);
                    try self.checkShowRow(who, entity, &row);
                    try menu_rules.checkRow(self, who, entity, &row);
                    try drag_rules.checkRow(self, who, entity, &row);
                }
            }
        }
    }

    /// A line of the game's strings that a row says (`"value": "@sure"`): there is one, and
    /// what it names of a row is something the row has.
    fn checkSaid(self: *Judge, who: []const u8, row: *const components.Reaction, known: ?*const Known) Error!void {
        const table = self.strings orelse return;
        const key = strings_mod.keyOf(row.getValue()) orelse return;
        if (words.hasValues(key) or (row.do != .ask and !components.reactions.Filler.isLine(row))) return;
        const line = table.lookup(key) orelse
            return self.fail("{s} says \"@{s}\", and {s} has no \"{s}\"", .{ who, key, strings_mod.file_name, key });
        try self.checkItemNames(who, line, known);
    }

    /// An `emit_event` that nothing hears: it stays on its own widget, and a script is told
    /// of what is pressed without it.
    fn checkEmitRow(self: *Judge, who: []const u8, entity: Entity, row: *const components.Reaction) Error!void {
        const event = row.getTarget();
        if (row.do != .emit_event or event.len == 0 or self.hearsCustom(entity, event)) return;
        const stays = "{s} emits \"{s}\", and nothing hears it: a screen's emit_event stays on the widget it is on. ";
        const listen = "a script is told without a row: zigame.on(\"{s}\", function(event) if event.{s} == \"{s}\" then ... end end). The game's own rows hear a variable: set_variable";
        if (row.on.screenEventName()) |heard| {
            const name = self.screen.getName(entity) orelse "";
            if (name.len != 0) return self.warn(stays ++ "Take the row out: " ++ listen, .{ who, event, heard, "widget", name });
            return self.warn(stays ++ "Give the widget a name and take the row out: " ++ listen, .{ who, event, heard, "widget", "its name" });
        }
        for ([_][]const u8{ components.screen_mod.shown_event, components.screen_mod.hidden_event }) |own| {
            if (row.on == .custom and std.mem.eql(u8, row.getEvent(), own)) return self.warn(stays ++ "Take the row out: " ++ listen, .{ who, event, own, "screen", self.screenName() });
        }
        try self.warn(stays ++ "Write a variable instead (set_variable): the game's rows and zigame.on(\"variable\") hear that", .{ who, event });
    }

    /// A `show_text` on something of this screen that says no line.
    fn checkShowRow(self: *Judge, who: []const u8, entity: Entity, row: *const components.Reaction) Error!void {
        const target = row.getTarget();
        if (row.do != .show_text or words.hasValues(target)) return;
        const at = if (target.len == 0) entity else bindings.findByName(self.screen, target) orelse return;
        if (self.screen.hasComponent(at, components.Text) or self.screen.hasComponent(at, components.Label)) return;
        const name = if (target.len == 0) who else target;
        if (!self.screen.hasComponent(at, components.Button)) return self.warn("{s} shows a line in {s}, which is no Text: nothing is said", .{ who, name });
        try self.warn("{s} shows a line in {s}, which is no Text: a Button's words are changed with \"do\": \"set_field\", \"target\": \"{s}/Button.label\"", .{ who, name, name });
    }

    /// What a script calls this screen: its name in the scene's list, else its file's.
    pub fn screenName(self: *const Judge) []const u8 {
        if (components.screens_mod.find(self.game)) |list| for (list.rows()) |*row| {
            var buffer: [components.screens_mod.max_path_len + 1]u8 = undefined;
            if (std.mem.eql(u8, row.resolvePath(&buffer), self.path)) return row.getName();
        };
        return std.fs.path.stem(self.path);
    }

    /// Whether a `custom` row on `entity` waits for `event`.
    fn hearsCustom(self: *const Judge, entity: Entity, event: []const u8) bool {
        for (self.registry.allMetas()) |*meta| {
            const table = meta.rowTable(components.reactions.table_name) orelse continue;
            if (table.stride != @sizeOf(components.Reaction)) continue;
            const ptr = self.screen.getComponentByMeta(entity, meta) orelse continue;
            for (0..field_access.rowCount(ptr, table)) |index| {
                var row: components.Reaction = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                if (row.on != .custom) continue;
                // A name with a value in it is known when it is raised.
                if (row.getEvent().len == 0 or words.hasValues(event) or std.mem.eql(u8, row.getEvent(), event)) return true;
            }
        }
        return false;
    }

    /// `type_text` and `type_key`: into a field there is, with a key there is.
    fn checkTypingRow(self: *Judge, who: []const u8, row: *const components.Reaction) Error!void {
        if (row.do != .type_text and row.do != .type_key) return;
        const target = row.getTarget();
        if (target.len != 0 and !words.hasValues(target)) {
            const entity = bindings.findByName(self.screen, target);
            if (entity == null or !self.screen.hasComponent(entity.?, TextField)) try self.warn("{s} types into \"{s}\", and no TextField on this screen is called that", .{ who, target });
        }
        const value = row.getValue();
        if (row.do == .type_text) {
            if (value.len == 0) try self.warn("{s} has a type_text row with no text in its value, so it types nothing", .{who});
            return;
        }
        if (words.hasValues(value) or std.meta.stringToEnum(keyboard.Word, value) != null) return;
        try self.warn("{s} presses \"{s}\", and type_key knows Backspace, Delete, Return, Left, Right, Up, Down, Home, End, Clear and Done", .{ who, value });
    }

    /// Only the names of a row: what else is in a reaction's line is read where it
    /// goes.
    fn checkItemNames(self: *Judge, who: []const u8, line: []const u8, row: ?*const Known) Error!void {
        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, index, '{')) |open| {
            const close = std.mem.indexOfScalarPos(u8, line, open + 1, '}') orelse return;
            index = close + 1;
            var terms = words.Terms.of(words.Name.of(line[open + 1 .. close]).name);
            while (terms.next()) |term| if (words.isOfRow(term.text)) try self.checkName(who, term.text, row);
        }
    }
};

test {
    _ = @import("ui_validate_rules_tests.zig");
}
