//! **The merge sheet and the conflict sheet**:
//! the person's `merge_lane`, opened from
//! a view's `⋯` Merge into main… or the tool bar's Merge chip, over the whole
//! lane grid.
//!
//! It asks for the plan first, off the frame (`Source.mergeStart`, which is
//! `ops/merge_background.zig` in the editor), and shows a spinner until it
//! answers. **The parts page** lists what the merge would take: each file,
//! and under a scene each entity it adds, removes or changes, every one
//! ticked; untick what to leave. **The conflict page** lists each thing both
//! copies changed with both values side by side and a choice — this copy or
//! main — plus all of one side. Merge sends one request (`files`,
//! `entities` and `choices`, or the whole lane when everything is ticked),
//! the sheet closes, the status strip and the lane's view say it is merging,
//! and a notice says what came of it. A merge that finds new conflicts (main
//! moved meanwhile) reopens on the conflict page with the same parts.
//!
//! Both pages are searched by typing from the eleventh row on. Enter ticks the
//! part the keys are on; a conflict has two sides, so Enter chooses neither.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const source_mod = @import("lane_views_source.zig");
const fitText = @import("chat_mentions.zig").fitText;

const Allocator = std.mem.Allocator;
const Source = source_mod.Source;

pub const sheet_tag = "merge-sheet";
pub const close_tag = "merge-close";
pub const cancel_tag = "merge-cancel";
pub const go_tag = "merge-go";
pub const next_tag = "merge-next";
pub const back_tag = "merge-back";
pub const all_lane_tag = "merge-all-lane";
pub const all_main_tag = "merge-all-main";
pub const planning_tag = "merge-planning";
/// The list on either page, whose height the sheet takes
/// (`preview_pane.fittedSheetRect`).
pub const list_tag = "merge-list";
/// The search of either page, and its clear button.
pub const search_tag = "merge-search";
pub const search_clear_tag = "merge-search-clear";
/// Rows and choices past this many draw untagged.
pub const max_tagged = 24;
/// Each row's checkbox, in the order the parts page lists them.
pub const row_tags = tagList("merge-row-");
/// Each conflict's "this copy" and "main" choices, in the page's order.
pub const lane_tags = tagList("merge-lane-");
pub const main_tags = tagList("merge-main-");

pub const sheet_width: f32 = 620;
/// With less room than this across, a sentence beside two buttons is a word a
/// line, and pushes the list and the footer off a low sheet.
const narrow_room: f32 = 320;
/// And with less than this, while something is searched for, that sentence is left
/// out: its second line is the list's.
const sentence_room: f32 = 360;

fn tagList(comptime prefix: []const u8) [max_tagged][]const u8 {
    var out: [max_tagged][]const u8 = undefined;
    for (&out, 0..) |*slot, index| slot.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return out;
}

pub const Page = enum { closed, planning, parts, conflicts };

/// What the sheet is waiting for from `Source.mergeTake`.
const Waiting = enum { none, plan, merge };

/// One row of the parts page: a file, or one entity of a scene under it.
pub const Row = struct {
    /// Project-relative (into the answer).
    path: []const u8,
    /// The entity's id in the lane's file; null on the file's own row.
    entity: ?u32 = null,
    /// The entity's name.
    name: []const u8 = "",
    /// `added`, `removed`, `changed` for an entity.
    change: []const u8 = "",
    /// The file's row: its index in the answer's `changes`, or null for a
    /// file only conflicts name (it merges whole once they are settled).
    file_change: ?usize = null,
    /// Conflicts in this file.
    conflicts: u32 = 0,
    take: bool = true,
};

pub const MergeSheet = struct {
    allocator: ?Allocator = null,
    page: Page = .closed,
    /// Off the screen for a moment, with all that was chosen
    /// (`PreviewPane.putAway`).
    away: bool = false,
    waiting: Waiting = .none,
    lane: source_mod.Name = .{},
    answer: ?api.MergeLaneAnswer = null,
    rows: std.ArrayList(Row) = .empty,
    /// Per conflict of `answer`: the side chosen, null while open.
    choices: std.ArrayList(?api.MergeSide) = .empty,
    /// Whether `rows` are the plan's parts (the conflict page can go Back to
    /// them); false after a merge came back with conflicts, whose parts are
    /// `kept_files` and `kept_entities`.
    has_parts: bool = false,
    kept_files: std.ArrayList([]u8) = .empty,
    kept_entities: std.ArrayList([]u8) = .empty,
    notice: source_mod.Text(200) = .{},
    notice_fresh: bool = false,
    search: search_field.Search = .{},
    /// The page the search was made on: the next one starts with its own.
    searched: Page = .closed,
    /// The sheet's floating window as of the last frame it drew: the pointer
    /// events dvui routes to it (`floating_win`), for `holdPointer`.
    window: ?dvui.Id = null,

    pub fn isOpen(self: *const MergeSheet) bool {
        return self.page != .closed and !self.away;
    }

    /// **Open on lane `name`**: ask for its plan; the sheet shows a spinner
    /// until it answers. A merge of the person's still running says so instead.
    pub fn open(self: *MergeSheet, allocator: Allocator, source: Source, name: []const u8) void {
        self.allocator = allocator;
        // Refused, nothing changes: a merge still running may yet reopen the
        // sheet on its conflicts with the parts it kept.
        if (!source.mergeStart(.{ .name = name, .plan = true })) {
            self.say("A merge is still running: try again when it is done.");
            return;
        }
        self.drop();
        self.dropKept();
        self.lane = .of(name);
        self.waiting = .plan;
        self.page = .planning;
        self.away = false;
    }

    /// Close the sheet. A plan still coming is dropped when it comes; a
    /// merge already sent goes on (its notice still comes, and its conflicts
    /// reopen the sheet with the parts it was sent with).
    pub fn close(self: *MergeSheet) void {
        self.page = .closed;
        self.away = false;
        self.drop();
        if (self.waiting != .merge) self.dropKept();
    }

    pub fn deinit(self: *MergeSheet) void {
        self.close();
        self.dropKept();
        const allocator = self.allocator orelse return;
        self.rows.deinit(allocator);
        self.choices.deinit(allocator);
        self.kept_files.deinit(allocator);
        self.kept_entities.deinit(allocator);
    }

    /// What came of a merge, or why it could not start, once.
    pub fn takeNotice(self: *MergeSheet) ?[]const u8 {
        if (!self.notice_fresh) return null;
        self.notice_fresh = false;
        return self.notice.slice();
    }

    /// **Each frame**, drawn or not: take the answer it waits for.
    pub fn pump(self: *MergeSheet, source: Source) void {
        if (self.waiting == .none) return;
        const result = source.mergeTake() orelse return;
        const was = self.waiting;
        self.waiting = .none;
        const answer = result catch |err| {
            var buffer: [120]u8 = undefined;
            self.say(std.fmt.bufPrint(&buffer, "{s} did not merge: {s}", .{ self.lane.slice(), @errorName(err) }) catch "It did not merge");
            self.close();
            return;
        };
        if (was == .plan and self.page != .planning) {
            answer.deinit();
            return;
        }
        if (answer.refused.len > 0) {
            self.say(answer.refused);
            answer.deinit();
            self.close();
            return;
        }
        switch (was) {
            .plan => self.planned(answer) catch {
                self.say("Out of memory reading the plan.");
                self.close();
            },
            .merge => self.merged(answer) catch {
                self.say("Out of memory reading the merge.");
                self.close();
            },
            .none => unreachable,
        }
    }

    fn planned(self: *MergeSheet, answer: api.MergeLaneAnswer) Allocator.Error!void {
        const allocator = self.allocator.?;
        self.drop();
        self.answer = answer;
        for (answer.changes, 0..) |change, index| {
            try self.rows.append(allocator, .{ .path = change.path, .file_change = index, .conflicts = conflictsIn(answer.conflicts, change.path) });
            for (change.entities) |entity| try self.rows.append(allocator, .{ .path = change.path, .entity = entity.id, .name = entity.name, .change = entity.change });
        }
        // A file with a conflict is not among the changes until it is settled.
        for (answer.conflicts) |conflict| {
            if (self.fileRow(conflict.path) != null) continue;
            try self.rows.append(allocator, .{ .path = conflict.path, .conflicts = conflictsIn(answer.conflicts, conflict.path) });
        }
        try self.resetChoices();
        self.has_parts = true;
        self.page = .parts;
    }

    fn merged(self: *MergeSheet, answer: api.MergeLaneAnswer) Allocator.Error!void {
        var buffer: [200]u8 = undefined;
        if (answer.open() > 0) {
            // Main moved since the plan: settle these, with the same parts.
            self.drop();
            self.answer = answer;
            try self.resetChoices();
            self.has_parts = false;
            self.page = .conflicts;
            self.say(std.fmt.bufPrint(&buffer, "Main changed meanwhile: {d} conflict{s} to settle before {s} merges", .{ answer.open(), plural(answer.open()), self.lane.slice() }) catch "Conflicts to settle");
            return;
        }
        if (answer.commit.len > 0) {
            self.say(std.fmt.bufPrint(&buffer, "Merged {s} into main: {s}", .{ self.lane.slice(), answer.subject }) catch "Merged into main");
        } else {
            self.say("Nothing to merge: main has it all.");
        }
        answer.deinit();
        self.close();
    }

    fn resetChoices(self: *MergeSheet) Allocator.Error!void {
        const answer = self.answer orelse return;
        self.choices.clearRetainingCapacity();
        for (answer.conflicts) |conflict| try self.choices.append(self.allocator.?, conflict.chosen);
    }

    /// Free the answer and the rows built on it.
    fn drop(self: *MergeSheet) void {
        self.searched = .closed;
        if (self.answer) |answer| answer.deinit();
        self.answer = null;
        self.rows.clearRetainingCapacity();
        self.choices.clearRetainingCapacity();
        self.has_parts = false;
    }

    fn dropKept(self: *MergeSheet) void {
        const allocator = self.allocator orelse return;
        for (self.kept_files.items) |path| allocator.free(path);
        for (self.kept_entities.items) |spec| allocator.free(spec);
        self.kept_files.clearRetainingCapacity();
        self.kept_entities.clearRetainingCapacity();
    }

    fn say(self: *MergeSheet, text: []const u8) void {
        self.notice.set(text);
        self.notice_fresh = true;
    }

    // ─── The request ─────────────────────────────────────────────────────

    /// **What Merge sends**: the whole lane when every row is ticked, else the
    /// ticked files (`files`) and, for a scene with only some entities
    /// ticked, those (`entities`, `path#id`); and a choice per conflict in
    /// what it takes. Strings live in `arena` or the answer.
    pub fn request(self: *const MergeSheet, arena: Allocator) Allocator.Error!api.MergeLaneRequest {
        var files: std.ArrayList([]const u8) = .empty;
        var entities: std.ArrayList([]const u8) = .empty;
        if (self.has_parts) {
            if (!self.allTaken()) {
                var index: usize = 0;
                while (index < self.rows.items.len) : (index += 1) {
                    const row = self.rows.items[index];
                    if (row.entity != null) continue;
                    const first = index + 1;
                    const end = self.entitiesEnd(index);
                    if (end == first) {
                        if (row.take) try files.append(arena, row.path);
                        continue;
                    }
                    var taken: usize = 0;
                    for (self.rows.items[first..end]) |entity| taken += @intFromBool(entity.take);
                    if (!row.take or taken == 0) continue;
                    if (taken == end - first) {
                        try files.append(arena, row.path);
                        continue;
                    }
                    for (self.rows.items[first..end]) |entity| {
                        if (entity.take) try entities.append(arena, try std.fmt.allocPrint(arena, "{s}#{d}", .{ row.path, entity.entity.? }));
                    }
                }
            }
        } else {
            for (self.kept_files.items) |path| try files.append(arena, path);
            for (self.kept_entities.items) |spec| try entities.append(arena, spec);
        }
        var choices: std.ArrayList(api.MergeChoice) = .empty;
        if (self.answer) |answer| {
            for (answer.conflicts, self.choices.items) |conflict, choice| {
                const side = choice orelse continue;
                if (!self.relevant(conflict)) continue;
                try choices.append(arena, .{ .item = conflict.item, .take = side });
            }
        }
        return .{ .name = self.lane.slice(), .files = files.items, .entities = entities.items, .choices = choices.items };
    }

    fn allTaken(self: *const MergeSheet) bool {
        for (self.rows.items) |row| {
            if (!row.take) return false;
        }
        return true;
    }

    fn anyTaken(self: *const MergeSheet) bool {
        for (self.rows.items) |row| {
            if (row.take) return true;
        }
        return false;
    }

    /// The row after the last entity row under file row `index`.
    fn entitiesEnd(self: *const MergeSheet, index: usize) usize {
        var end = index + 1;
        while (end < self.rows.items.len and self.rows.items[end].entity != null) end += 1;
        return end;
    }

    fn fileRow(self: *const MergeSheet, path: []const u8) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (row.entity == null and std.mem.eql(u8, row.path, path)) return index;
        }
        return null;
    }

    /// Whether the merge takes the file this conflict is in.
    fn relevant(self: *const MergeSheet, conflict: api.MergeConflict) bool {
        if (!self.has_parts) return true;
        const index = self.fileRow(conflict.path) orelse return false;
        return self.rows.items[index].take;
    }

    /// Conflicts the merge would meet that have no choice yet.
    pub fn openConflicts(self: *const MergeSheet) usize {
        const answer = self.answer orelse return 0;
        var count: usize = 0;
        for (answer.conflicts, self.choices.items) |conflict, choice| {
            if (choice == null and self.relevant(conflict)) count += 1;
        }
        return count;
    }

    fn relevantConflicts(self: *const MergeSheet) usize {
        const answer = self.answer orelse return 0;
        var count: usize = 0;
        for (answer.conflicts) |conflict| count += @intFromBool(self.relevant(conflict));
        return count;
    }

    /// A file's box sets its entities'; an entity's sets its file's (ticked
    /// while any of its entities is).
    pub fn toggled(self: *MergeSheet, index: usize) void {
        const rows = self.rows.items;
        if (rows[index].entity == null) {
            for (rows[index + 1 .. self.entitiesEnd(index)]) |*entity| entity.take = rows[index].take;
            return;
        }
        var file = index;
        while (rows[file].entity != null) file -= 1;
        var any = false;
        for (rows[file + 1 .. self.entitiesEnd(file)]) |entity| any = any or entity.take;
        rows[file].take = any;
    }

    /// Every conflict the merge meets to one side: of what is searched for, while
    /// something is, so that nothing out of sight changes.
    pub fn chooseAll(self: *MergeSheet, side: api.MergeSide) void {
        const answer = self.answer orelse return;
        const query = self.search.text();
        for (answer.conflicts, self.choices.items) |*conflict, *choice| {
            if (list_find.matches(query, conflictEntry(conflict))) choice.* = side;
        }
    }

    /// Whether the search finds row `index` itself.
    fn isFound(self: *const MergeSheet, query: []const u8, index: usize) bool {
        const row = self.rows.items[index];
        var buffer: [64]u8 = undefined;
        const what = self.whatOf(row, &buffer);
        return list_find.matches(query, if (row.entity != null)
            .{ .name = row.name, .group = row.path, .about = what }
        else
            .{ .name = std.fs.path.basename(row.path), .place = row.path, .about = what });
    }

    /// Whether the search leaves row `index`: what it finds, and the file over an
    /// entity it finds.
    fn isLeft(self: *const MergeSheet, query: []const u8, index: usize) bool {
        if (self.isFound(query, index)) return true;
        if (self.rows.items[index].entity != null) return false;
        for (index + 1..self.entitiesEnd(index)) |under| {
            if (self.isFound(query, under)) return true;
        }
        return false;
    }

    /// **Merge**: send the request, keep its parts for a retry, close.
    pub fn startMerge(self: *MergeSheet, source: Source) void {
        const allocator = self.allocator orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const sent = self.request(arena_state.allocator()) catch {
            self.say("Out of memory making the merge.");
            return;
        };
        if (!source.mergeStart(sent)) {
            self.say("A merge is still running: try again when it is done.");
            return;
        }
        self.keep(sent) catch {};
        self.waiting = .merge;
        self.page = .closed;
        self.drop();
    }

    fn keep(self: *MergeSheet, sent: api.MergeLaneRequest) Allocator.Error!void {
        const allocator = self.allocator.?;
        var files: std.ArrayList([]u8) = .empty;
        errdefer {
            for (files.items) |path| allocator.free(path);
            files.deinit(allocator);
        }
        for (sent.files) |path| try files.append(allocator, try allocator.dupe(u8, path));
        var entities: std.ArrayList([]u8) = .empty;
        errdefer {
            for (entities.items) |spec| allocator.free(spec);
            entities.deinit(allocator);
        }
        for (sent.entities) |spec| try entities.append(allocator, try allocator.dupe(u8, spec));
        self.dropKept();
        self.kept_files.deinit(allocator);
        self.kept_entities.deinit(allocator);
        self.kept_files = files;
        self.kept_entities = entities;
    }

    // ─── Drawing ─────────────────────────────────────────────────────────

    /// **The pointer events that are the sheet's**, held from what draws
    /// before it. The sheet shows over the views, so it draws after them;
    /// but the main picture acts on any press nothing claimed, and would
    /// take a press on the sheet's own boxes first. `holdPointer` marks them
    /// handled for the views; `releasePointer` gives them back to the sheet.
    pub const Held = struct {
        events: [8]*dvui.Event = undefined,
        count: usize = 0,
    };

    pub fn holdPointer(self: *const MergeSheet) Held {
        var held: Held = .{};
        if (!self.isOpen()) return held;
        const window = self.window orelse return held;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .mouse or held.count == held.events.len) continue;
            if (event.evt.mouse.floating_win != window) continue;
            switch (event.evt.mouse.action) {
                .focus, .press, .release, .wheel_x, .wheel_y => {},
                .motion, .position => continue,
            }
            event.handled = true;
            held.events[held.count] = event;
            held.count += 1;
        }
        return held;
    }

    pub fn releasePointer(held: *const Held) void {
        for (held.events[0..held.count]) |event| event.handled = false;
    }

    /// **Esc forgets the words of the search, and then closes the sheet**, taken
    /// before the views and the main picture draw: they come first in the frame
    /// and have an Esc of their own (the grid back, the drawer shut).
    pub fn takeEscape(self: *MergeSheet) void {
        if (!self.isOpen()) return;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            if (!self.search.clear()) self.close();
            return;
        }
    }

    /// The sheet in `rect` (the pane's lane grid), when it is open.
    pub fn draw(self: *MergeSheet, source: Source, rect: dvui.Rect) void {
        if (!self.isOpen()) return;
        const theme = ds.tokens.current;
        const padding = layout.snap(theme.space_lg);
        var sheet = ds.glass(@src())
            .rect(rect)
            .solid(true)
            .tag(sheet_tag)
            .gap(layout.snap(theme.space_sm))
            .padding(padding)
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        theme_dvui.focusGlassOnPress(sheet);
        const room = @max(0, rect.w - 2 * padding);
        if (self.searched != self.page) {
            self.searched = self.page;
            self.search.reset();
        }
        switch (self.page) {
            .closed => {},
            .planning => self.drawPlanning(),
            .parts => self.drawParts(source, room),
            .conflicts => self.drawConflicts(source, room),
        }
        // A press or the wheel on the sheet that no widget of it took is the
        // sheet's still, so nothing drawn after it acts on it (`holdPointer`
        // keeps it from what drew before).
        const floater = sheet.floater orelse return;
        self.window = floater.data().id;
        const data = floater.data();
        const area = data.rectScale().r;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            switch (event.evt.mouse.action) {
                .focus, .press, .release, .wheel_x, .wheel_y => {},
                .motion, .position => continue,
            }
            if (!dvui.eventMatch(event, .{ .id = data.id, .r = area })) continue;
            event.handle(@src(), data);
        }
    }

    /// The title row and its ×; true when × was pressed.
    fn header(self: *MergeSheet, title: []const u8) bool {
        return self.headerWith(title, null);
    }

    /// `header`, with the search over `searched` entries beside the title: in a low
    /// window it takes no row from the list (as in Prefabs and Scenes).
    fn headerWith(self: *MergeSheet, title: []const u8, searched: ?usize) bool {
        const theme = ds.tokens.current;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
        defer row.deinit();
        var wrap = dvui.box(@src(), .{}, .{ .gravity_x = 1, .gravity_y = 0.5 });
        const closed = ds.iconButton(@src(), "close_merge", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw();
        wrap.deinit();
        dvui.labelNoFmt(@src(), title, .{ .ellipsize = searched == null }, .{
            .font = ds.fontMedium(theme.font_size_lg),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .expand = if (searched == null) .horizontal else .none,
        });
        if (searched) |total| self.search.draw(@src(), total, .{ .tag = search_tag, .clear_tag = search_clear_tag, .in_row = true });
        return closed;
    }

    fn line(text: []const u8, colour: dvui.Color, id: usize) void {
        const theme = ds.tokens.current;
        dvui.labelNoFmt(@src(), text, .{ .ellipsize = true }, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = colour },
            .expand = .horizontal,
            .id_extra = id,
        });
    }

    /// The words over the list: a sentence, which wraps in a narrow window.
    fn sentence(text: []const u8) void {
        const theme = ds.tokens.current;
        theme_dvui.words(@src(), text, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.text_secondary } });
    }

    fn drawPlanning(self: *MergeSheet) void {
        const theme = ds.tokens.current;
        var title_buffer: [96]u8 = undefined;
        if (self.header(std.fmt.bufPrint(&title_buffer, "Merge {s} into main", .{self.lane.slice()}) catch "Merge into main")) return self.close();
        {
            var middle = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .both });
            defer middle.deinit();
            var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .tag = planning_tag,
            });
            defer column.deinit();
            var spin = dvui.box(@src(), .{}, .{ .gravity_x = 0.5 });
            ds.loader(@src()).size(.sm).draw();
            spin.deinit();
            var text_buffer: [120]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&text_buffer, "Reading what {s} changed…", .{self.lane.slice()}) catch "Reading what it changed…", .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme.text_secondary },
                .gravity_x = 0.5,
            });
        }
        var footer = footerBox(@src());
        defer footer.deinit();
        if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).gravityX(1).draw()) self.close();
    }

    fn footerBox(src: std.builtin.SourceLocation) *dvui.BoxWidget {
        return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
    }

    /// The list's own viewport (`layout.list_viewport`): without a cap the
    /// footer is pushed off the sheet.
    fn listViewport(src: std.builtin.SourceLocation) *dvui.BoxWidget {
        return dvui.box(src, .{ .dir = .vertical }, .{
            .expand = .both,
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport },
        });
    }

    /// The list in it, starting on the title's line and clear of the scroll
    /// bar.
    fn listBox(src: std.builtin.SourceLocation, gap: f32) *dvui.BoxWidget {
        return dvui.box(src, .{ .dir = .vertical, .gap = layout.snap(gap) }, .{
            .tag = list_tag,
            .expand = .horizontal,
            .padding = .{ .x = layout.snap(layout.text_inset), .w = layout.snap(ds.tokens.current.space_md) },
        });
    }

    /// What `listBox` keeps at its sides.
    fn listSides() f32 {
        return layout.snap(layout.text_inset) + layout.snap(ds.tokens.current.space_md);
    }

    fn drawParts(self: *MergeSheet, source: Source, room: f32) void {
        const theme = ds.tokens.current;
        var title_buffer: [96]u8 = undefined;
        if (self.header(std.fmt.bufPrint(&title_buffer, "Merge {s} into main", .{self.lane.slice()}) catch "Merge into main")) return self.close();
        const total = self.rows.items.len;
        // In a low window its lines are the list's.
        if (!search_field.crowds(total)) sentence(if (total == 0) "Nothing to merge: main has it all." else "What it changed since it began. Untick what to leave out.");
        self.search.draw(@src(), total, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search the changes", .under_title = true });
        const query = self.search.text();
        var left: usize = 0;
        var first_found: ?usize = null;
        for (0..total) |index| {
            if (!self.isLeft(query, index)) continue;
            if (first_found == null and self.isFound(query, index)) first_found = left;
            left += 1;
        }
        // Onto what was found, not onto the file it is in.
        if (self.search.typed and query.len > 0) self.search.at = first_found;
        const picked = self.search.settle(left);
        {
            var viewport = listViewport(@src());
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var list = listBox(@src(), theme.space_2xs);
            defer list.deinit();
            // In the list, where its lines push no button off the sheet.
            if (left == 0 and total > 0) search_field.nothingInset(@src(), "change", query);
            var position: usize = 0;
            for (0..total) |index| {
                if (!self.isLeft(query, index)) continue;
                if (picked == position) {
                    self.rows.items[index].take = !self.rows.items[index].take;
                    self.toggled(index);
                }
                self.drawRow(index, position, room - listSides());
                position += 1;
            }
        }
        var footer = footerBox(@src());
        defer footer.deinit();
        const still_open = self.openConflicts();
        if (still_open > 0) {
            var next_buffer: [48]u8 = undefined;
            if (layout.button(@src(), std.fmt.bufPrint(&next_buffer, "Settle {d} conflict{s}…", .{ still_open, plural(still_open) }) catch "Settle conflicts…", .filled).tag(next_tag).gravityX(1).draw()) {
                self.page = .conflicts;
            }
        } else if (layout.button(@src(), "Merge", .filled).tag(go_tag).disabled(!self.anyTaken()).gravityX(1).draw()) {
            if (self.anyTaken()) self.startMerge(source);
            return;
        }
        if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).gravityX(1).draw()) return self.close();
        var count_buffer: [64]u8 = undefined;
        var taken: usize = 0;
        for (self.rows.items) |row| taken += @intFromBool(row.take);
        const ticked = std.fmt.bufPrint(&count_buffer, "{d} of {d} ticked · Undo takes the merge back", .{ taken, self.rows.items.len }) catch "";
        countLine(footer, ticked, " · Undo takes the merge back", 1);
    }

    /// A count beside the buttons, whole: without `extra` at its end where the
    /// row has no room for that, and not at all where it has none for the rest.
    fn countLine(row: *const dvui.BoxWidget, text: []const u8, extra: []const u8, id: usize) void {
        const theme = ds.tokens.current;
        const room = row.child_rect.w - 2 * layout.text_inset;
        for ([_][]const u8{ text, text[0..text.len -| extra.len] }) |form| {
            if (ds.font(theme.font_size_md).textSize(form).w <= room) return line(form, theme.text_muted, id);
        }
    }

    fn drawRow(self: *MergeSheet, index: usize, position: usize, room: f32) void {
        const theme = ds.tokens.current;
        const row = &self.rows.items[index];
        const indent: f32 = if (row.entity != null) layout.snap(theme.space_xl) else 0;
        var what_buffer: [64]u8 = undefined;
        const what = self.whatOf(row.*, &what_buffer);
        var strip = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .padding = .{ .x = indent },
            .id_extra = index,
        });
        defer strip.deinit();
        self.search.mark(position, strip.data());
        const what_font = ds.font(theme.font_size_sm);
        dvui.labelNoFmt(@src(), what, .{}, .{
            .font = what_font,
            .color_text = .{ .color = if (row.conflicts > 0) theme.warning else theme.text_secondary },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .id_extra = index,
        });
        var label_buffer: [160]u8 = undefined;
        const label = if (row.entity) |id|
            std.fmt.bufPrint(&label_buffer, "{s}  #{d}", .{ if (row.name.len > 0) row.name else "(no name)", id }) catch row.name
        else
            row.path;
        // The box, its gap and the words on the right take the rest.
        const label_room = @max(40, room - indent - what_font.textSize(what).w - 3 * layout.snap(theme.space_sm) - layout.control_height);
        var fit_buffer: [192]u8 = undefined;
        const shown = fitText(ds.font(theme.font_size_md), label, label_room, &fit_buffer);
        var wrap = dvui.box(@src(), .{}, .{
            .gravity_y = 0.5,
            .id_extra = index,
            .tag = if (index < max_tagged) row_tags[index] else null,
        });
        defer wrap.deinit();
        if (ds.checkbox(@src(), &row.take).label(shown).idExtra(index).draw()) self.toggled(index);
    }

    /// The words at a row's right: what the merge does to it.
    fn whatOf(self: *const MergeSheet, row: Row, buffer: []u8) []const u8 {
        if (row.entity != null) return row.change;
        if (row.conflicts > 0) return std.fmt.bufPrint(buffer, "{d} conflict{s}", .{ row.conflicts, plural(row.conflicts) }) catch "conflicts";
        const answer = self.answer orelse return "";
        const change = answer.changes[row.file_change orelse return ""];
        if (std.mem.eql(u8, change.how, "scene")) return "scene, by entity";
        if (std.mem.eql(u8, change.change, "added")) return "new";
        if (std.mem.eql(u8, change.change, "removed")) return "removed";
        if (std.mem.eql(u8, change.how, "text")) return "merged line by line";
        return "taken whole";
    }

    fn drawConflicts(self: *MergeSheet, source: Source, room: f32) void {
        const theme = ds.tokens.current;
        const narrow = room < narrow_room;
        const total = self.relevantConflicts();
        const low = search_field.crowds(total);
        if (self.headerWith(if (low) "Conflicts" else "Both copies changed these", if (low) total else null)) return self.close();
        if (!low) self.search.draw(@src(), total, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search the conflicts", .under_title = true });
        const query = self.search.text();
        var left: usize = 0;
        if (self.answer) |answer| for (answer.conflicts) |*conflict| {
            left += @intFromBool(self.relevant(conflict.*) and list_find.matches(query, conflictEntry(conflict)));
        };
        _ = self.search.settle(left);
        const asks = query.len == 0 or room >= sentence_room;
        {
            // A copy's name can be long: the sentence wraps, and the row grows.
            var choose = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer choose.deinit();
            if (layout.button(@src(), if (query.len > 0) "Main for these" else "All main", .outlined).tag(all_main_tag).disabled(left == 0).gravityX(1).draw()) self.chooseAll(.main);
            if (layout.button(@src(), if (query.len > 0) "Copy for these" else "All this copy", .outlined).tag(all_lane_tag).disabled(left == 0).gravityX(1).draw()) self.chooseAll(.lane);
            const inset = layout.snap(layout.text_inset);
            if (asks and !narrow) self.askWhich(.{ .padding = .{ .x = inset, .w = inset }, .gravity_y = 0.5 });
        }
        {
            var viewport = listViewport(@src());
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var list = listBox(@src(), theme.space_sm);
            defer list.deinit();
            if (left == 0 and total > 0) search_field.nothingInset(@src(), "conflict", query) else if (asks and narrow) self.askWhich(.{ .padding = dvui.Rect.all(0) });
            if (self.answer) |answer| {
                var shown: usize = 0;
                for (answer.conflicts, 0..) |conflict, index| {
                    if (!self.relevant(conflict) or !list_find.matches(query, conflictEntry(&conflict))) continue;
                    self.drawConflict(conflict, index, shown, room - listSides());
                    shown += 1;
                }
            }
        }
        const still_open = self.openConflicts();
        var count_buffer: [64]u8 = undefined;
        const chosen = std.fmt.bufPrint(&count_buffer, "{d} of {d} chosen", .{ total - still_open, total }) catch "";
        // Why Merge waits, also for a conflict the search hides. Three buttons leave
        // it no room in a narrow window: there it has a line of its own.
        if (narrow) line(chosen, theme.text_muted, 2);
        var footer = footerBox(@src());
        defer footer.deinit();
        if (layout.button(@src(), "Merge", .filled).tag(go_tag).disabled(still_open > 0).gravityX(1).draw()) {
            if (still_open == 0) self.startMerge(source);
            return;
        }
        if (layout.button(@src(), "Cancel", .ghost).tag(cancel_tag).gravityX(1).draw()) return self.close();
        if (self.has_parts and layout.button(@src(), "Back", .ghost).tag(back_tag).gravityX(1).draw()) self.page = .parts;
        if (!narrow) countLine(footer, chosen, "", 2);
    }

    /// What is asked of each choice.
    fn askWhich(self: *const MergeSheet, options: dvui.Options) void {
        const theme = ds.tokens.current;
        var buffer: [120]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Keep {s}'s value or main's, for each:", .{self.lane.slice()}) catch "Keep this copy's value or main's, for each:";
        const words: dvui.Options = .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.text_secondary } };
        theme_dvui.words(@src(), text, words.override(options));
    }

    /// One conflict: what it is, then this copy's value and main's side by
    /// side, each with its choice above it.
    fn drawConflict(self: *MergeSheet, conflict: api.MergeConflict, index: usize, shown: usize, room: f32) void {
        const theme = ds.tokens.current;
        const inner = layout.snap(theme.space_sm);
        var block = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{
            .expand = .horizontal,
            .padding = dvui.Rect.all(inner),
            .border = dvui.Rect.all(layout.snap(theme.border_width)),
            .color_border = .{ .color = theme.border_subtle },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .id_extra = index,
        });
        defer block.deinit();
        self.search.mark(shown, block.data());
        var title_buffer: [160]u8 = undefined;
        const title = if (conflict.entity) |id|
            (if (conflict.field.len > 0)
                std.fmt.bufPrint(&title_buffer, "{s}  #{d} · {s}.{s}", .{ conflict.name, id, conflict.component, conflict.field })
            else if (conflict.component.len > 0)
                std.fmt.bufPrint(&title_buffer, "{s}  #{d} · {s}", .{ conflict.name, id, conflict.component })
            else
                std.fmt.bufPrint(&title_buffer, "{s}  #{d}", .{ conflict.name, id })) catch conflict.item
        else
            conflict.path;
        const title_font = ds.fontSemibold(theme.font_size_md);
        var fit_buffer: [192]u8 = undefined;
        dvui.labelNoFmt(@src(), fitText(title_font, title, room - 2 * inner, &fit_buffer), .{}, .{
            .font = title_font,
            .color_text = .{ .color = theme.text_primary },
            .id_extra = index,
        });
        // A sentence wraps, never ends in "…" (src/editor/CLAUDE.md).
        theme_dvui.words(@src(), conflict.what, .{
            .font = ds.font(theme.font_size_sm),
            .color_text = .{ .color = theme.text_secondary },
            .id_extra = index,
        });
        var sides = dvui.box(@src(), .{ .dir = .horizontal, .gap = inner }, .{ .expand = .horizontal, .id_extra = index });
        defer sides.deinit();
        const half = @max(60, (room - 3 * inner) / 2);
        const choice = &self.choices.items[index];
        inline for (.{ api.MergeSide.lane, api.MergeSide.main }) |side| {
            const extra = index * 2 + @backingInt(side);
            var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{
                .min_size_content = .{ .w = half, .h = 0 },
                .max_size_content = .{ .w = half, .h = dvui.max_float_safe },
                .id_extra = extra,
            });
            defer column.deinit();
            {
                const tags = if (side == .lane) &lane_tags else &main_tags;
                var wrap = dvui.box(@src(), .{}, .{ .id_extra = extra, .tag = if (shown < max_tagged) tags[shown] else null });
                defer wrap.deinit();
                if (ds.radio(@src(), choice.* == side, if (side == .lane) "This copy" else "Main").idExtra(extra).draw()) choice.* = side;
            }
            const value = if (side == .lane) conflict.lane else conflict.main;
            const value_font = ds.fontMono(theme.font_size_sm);
            var value_buffer: [192]u8 = undefined;
            dvui.labelNoFmt(@src(), fitText(value_font, value orelse "(removed)", half - 2 * inner, &value_buffer), .{}, .{
                .font = value_font,
                .color_text = .{ .color = if (value == null) theme.text_muted else theme.text_primary },
                .background = true,
                .color_fill = .{ .color = theme.surface_2 },
                .corners = dvui.CornerRect.round(theme.radius_sm),
                .padding = dvui.Rect.all(layout.snap(theme.space_2xs)),
                .expand = .horizontal,
                .id_extra = extra,
            });
        }
    }
};

fn conflictsIn(conflicts: []const api.MergeConflict, path: []const u8) u32 {
    var count: u32 = 0;
    for (conflicts) |conflict| count += @intFromBool(std.mem.eql(u8, conflict.path, path));
    return count;
}

/// What the search reads of a conflict.
fn conflictEntry(conflict: *const api.MergeConflict) list_find.Entry {
    return .{
        .name = if (conflict.name.len > 0) conflict.name else std.fs.path.basename(conflict.path),
        .group = conflict.component,
        .about = conflict.what,
        .also = conflict.field,
        .place = conflict.path,
    };
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

test {
    _ = @import("merge_sheet_demo.zig");
    _ = @import("merge_sheet_tests.zig");
}
