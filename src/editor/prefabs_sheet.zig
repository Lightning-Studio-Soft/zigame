//! **`/prefabs` — the project's prefabs, and a way to put one in the picture**.
//!
//! A transient glass sheet over the picture, like `/assets` and `/camera`:
//! one row per `prefabs/*.json` — the prefab's name, its file and where
//! it is used — with three ways to act:
//!
//! - **drag a row out onto the picture**: a new instance stands on the first
//!   surface under the pointer, exactly where a dropped model would;
//! - **Place** (the row's `+`): a new instance where the editor camera looks,
//!   which is where the add palette puts a cube;
//! - **Make prefab** (the footer): the selected entity and its children become
//!   `prefabs/<name>.json`, and the entity its first instance.
//!
//! From the eleventh prefab on they can be searched by typing, and Enter places
//! the one the keys are on.
//!
//! Everything it shows is `ops.listPrefabs` — the same answer `zigame prefab
//! ls` and the agent's `list_prefabs` get — and every verb is one op
//! (`instantiate`, `make_prefab`) the preview records as one direct edit.
//! The pure half is the rows and the drag's arithmetic; the preview owns the
//! world point a drop lands on (`PreviewPane.dropWorldPoint`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.prefabs);

const Allocator = std.mem.Allocator;

/// The sheet's panel.
pub const sheet_tag = "prefabs-sheet";
pub const close_tag = "prefabs.close";
/// The list, whose height the sheet takes (`preview_pane.fittedSheetRect`).
pub const list_tag = "prefabs.list";
/// The footer's "Make prefab" (from the selection).
pub const make_tag = "prefabs.make";
pub const problem_tag = "prefabs.problem";
/// The search and its clear button, in a project with many prefabs.
pub const search_tag = "prefabs.search";
pub const search_clear_tag = "prefabs.search.clear";

/// Sheet size, logical pixels.
pub const sheet_width: f32 = 480;

/// Rows held at once, and so all that is searched; a project with more says so.
pub const max_rows: usize = 256;
/// Longest prefab path a row keeps (the same ceiling a link has).
pub const max_path_len: usize = 128;
pub const max_name_len: usize = 64;
/// How far (physical pixels) a pressed row must travel to be a drag rather
/// than a click — the tree's rows use the same.
pub const drag_slop: f32 = 5;

/// One tag per row, and one per row's Place button (unique per frame).
pub fn rowTag(index: usize) []const u8 {
    return tagIn(&row_tags, index);
}

pub fn placeTag(index: usize) []const u8 {
    return tagIn(&place_tags, index);
}

const row_tags = tagList("prefabs.row.");
const place_tags = tagList("prefabs.place.");

fn tagList(comptime prefix: []const u8) [max_rows][]const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var list: [max_rows][]const u8 = undefined;
        for (0..max_rows) |index| list[index] = prefix ++ std.fmt.comptimePrint("{d}", .{index});
        return list;
    }
}

fn tagIn(list: *const [max_rows][]const u8, index: usize) []const u8 {
    return list[@min(index, max_rows - 1)];
}

/// One prefab, as `ops.listPrefabs` reported it. Fixed storage: the sheet is a
/// field of `PreviewPane` and must not allocate per frame.
pub const Row = struct {
    path_buffer: [max_path_len]u8 = @splat(0),
    path_len: usize = 0,
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: usize = 0,
    entities: u32 = 0,
    used_by: u32 = 0,
    in_scene: u32 = 0,
    problem_buffer: [96]u8 = @splat(0),
    problem_len: usize = 0,

    pub fn path(self: *const Row) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// The prefab root's name, or the file's own when it has none.
    pub fn name(self: *const Row) []const u8 {
        if (self.name_len > 0) return self.name_buffer[0..self.name_len];
        return std.fs.path.stem(self.path());
    }

    pub fn problem(self: *const Row) []const u8 {
        return self.problem_buffer[0..self.problem_len];
    }

    fn fill(self: *Row, summary: api.PrefabSummary) void {
        self.* = .{};
        self.path_len = copyInto(&self.path_buffer, summary.path);
        self.name_len = copyInto(&self.name_buffer, summary.name);
        self.problem_len = copyInto(&self.problem_buffer, summary.problem);
        self.entities = summary.entities;
        self.used_by = summary.used_by;
        self.in_scene = summary.in_scene;
    }
};

fn copyInto(buffer: []u8, text: []const u8) usize {
    const taken = @min(buffer.len, text.len);
    @memcpy(buffer[0..taken], text[0..taken]);
    return taken;
}

/// **A row's second line**: where the prefab is used — `2 entities · used 3× ·
/// 1 here` — or, for one that does not load, why.
pub fn usageText(buffer: []u8, row: *const Row) []const u8 {
    if (row.problem_len > 0) return row.problem();
    return std.fmt.bufPrint(buffer, "{d} entit{s} · used {d}× · {d} here", .{
        row.entities,
        if (row.entities == 1) "y" else "ies",
        row.used_by,
        row.in_scene,
    }) catch "";
}

/// Whether a press that started at `from` and is now at `to` is a drag.
pub fn isDrag(from: dvui.Point.Physical, to: dvui.Point.Physical) bool {
    return @abs(to.x - from.x) + @abs(to.y - from.y) >= drag_slop;
}

/// What the sheet asked the preview to do. A drop and a Place need the world
/// point and the camera, which are the preview's.
pub const Outcome = union(enum) {
    none,
    close,
    /// A new instance of row N where the editor camera looks.
    place: usize,
    /// A new instance of row N on the surface under `point` (physical).
    drop: struct { row: usize, point: dvui.Point.Physical },
    /// Make a prefab from the selection.
    make,
};

pub const PrefabsSheet = struct {
    open: bool = false,
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,
    /// More prefabs than `max_rows` exist.
    truncated: bool = false,
    search: search_field.Search = .{},
    problem_buffer: [120]u8 = @splat(0),
    problem_len: usize = 0,
    /// The row a press started on, and where — a drag out waits on it.
    drag_row: ?usize = null,
    drag_start: dvui.Point.Physical = .{},
    /// The press has travelled far enough to be a drag.
    dragging: bool = false,
    /// Where the pointer is while dragging.
    pointer: dvui.Point.Physical = .{},
    /// The sheet's own rect as last drawn: a release inside it is no drop.
    rect: dvui.Rect.Physical = .{},

    pub fn show(self: *PrefabsSheet, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.search.reset();
        self.setProblem("");
        self.cancelDrag();
        self.refresh(session, allocator);
    }

    /// Re-read the list through the op — after every change, so the counts
    /// are what the files say.
    pub fn refresh(self: *PrefabsSheet, session: *Session, allocator: Allocator) void {
        const list = session.ops().listPrefabs(allocator) catch |err| {
            log.warn("/prefabs: {s}", .{@errorName(err)});
            self.setProblem("The prefabs could not be listed.");
            return;
        };
        defer Session.freePrefabSummaries(allocator, list);
        self.count = @min(list.len, max_rows);
        self.truncated = list.len > max_rows;
        for (list[0..self.count], self.rows[0..self.count]) |summary, *row| row.fill(summary);
    }

    pub fn setProblem(self: *PrefabsSheet, text: []const u8) void {
        self.problem_len = copyInto(&self.problem_buffer, text);
    }

    pub fn problem(self: *const PrefabsSheet) []const u8 {
        return self.problem_buffer[0..self.problem_len];
    }

    pub fn visibleRows(self: *const PrefabsSheet) []const Row {
        return self.rows[0..self.count];
    }

    fn cancelDrag(self: *PrefabsSheet) void {
        self.drag_row = null;
        self.dragging = false;
    }

    /// The row being dragged out, once the press has become a drag.
    pub fn draggedRow(self: *const PrefabsSheet) ?*const Row {
        if (!self.dragging) return null;
        const index = self.drag_row orelse return null;
        if (index >= self.count) return null;
        return &self.rows[index];
    }

    /// **Draw the sheet** in `sheet_rect` and answer what it asked for.
    /// `subject` names what Make prefab would make (the selection), or null
    /// when there is nothing it can make.
    pub fn draw(self: *PrefabsSheet, scene: ds.GlassSceneHandle, sheet_rect: dvui.Rect, subject: ?[]const u8) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(layout.snap(theme.space_sm))
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        theme_dvui.focusGlassOnPress(sheet);
        if (sheet.floater) |floater| self.rect = floater.data().rectScale().r;

        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            if (self.dragging) {
                self.cancelDrag();
            } else if (!self.search.clear()) return .close;
        }

        const crowded = search_field.crowds(self.count);
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Prefabs", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            if (crowded) self.drawSearch(true) else ds.spacer(@src());
            if (ds.iconButton(@src(), "close_prefabs", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
        }
        if (!crowded) self.drawSearch(false);

        var outcome: Outcome = .none;
        {
            // The list's own viewport: a scroll area reports its whole content
            // as its minimum, so without a cap the footer is pushed off the
            // sheet (the assets sheet's rule).
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport },
            });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{
                .tag = list_tag,
                .expand = .horizontal,
                // The overlay scroll bar's own gutter, so it never covers a
                // row's Place button.
                .padding = .{ .w = layout.snap(theme.space_md) },
            });
            defer list.deinit();
            if (self.count == 0) {
                dvui.labelNoFmt(@src(), "No prefabs yet. Select something and press Make prefab.", .{}, .{
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                });
            }
            var left = list_find.order(self.search.text(), Row, self.visibleRows(), entryOf);
            const taken = self.search.settle(left.count());
            var position: usize = 0;
            while (left.next()) |index| : (position += 1) {
                const row = &self.rows[index];
                const placed = self.drawRow(row, index, position);
                if (placed or (taken == position and row.problem_len == 0)) outcome = .{ .place = index };
            }
            if (position == 0 and self.count > 0) search_field.nothing(@src(), "prefab", self.search.text());
        }
        if (self.followDrag()) |dropped| outcome = dropped;

        if (self.problem_len > 0 or self.truncated or !crowded) {
            var status = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer status.deinit();
            const has_problem = self.problem_len > 0;
            const hint = if (self.truncated) std.fmt.comptimePrint("More prefabs than fit: the first {d} are listed.", .{max_rows}) else "Drag a prefab onto the picture to add one there.";
            dvui.labelNoFmt(@src(), if (has_problem) self.problem() else hint, .{ .ellipsize = true }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (has_problem) theme.destructive else theme_dvui.onGlass(.weak) },
                .tag = if (has_problem) problem_tag else null,
            });
        }
        {
            // Its own box: the header is a row too, and the two are not one
            // grid (`ui_lint.column`).
            var holder = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer holder.deinit();
            var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .padding = .{ .x = layout.snap(layout.text_inset) },
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer footer.deinit();
            if (ds.button(@src(), "Make prefab")
                .tag(make_tag)
                .disabled(subject == null)
                .variant(.filled)
                .size(.sm)
                .icon("prefabs_make", ds.icons.component)
                .iconFirst()
                .draw()) outcome = .make;
            var subject_buffer: [96]u8 = undefined;
            const said = if (subject) |name|
                std.fmt.bufPrint(&subject_buffer, "from {s}", .{name}) catch "from the selection"
            else
                "Select an entity to make one";
            dvui.labelNoFmt(@src(), said, .{ .ellipsize = true }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            });
        }
        return outcome;
    }

    fn drawSearch(self: *PrefabsSheet, beside_title: bool) void {
        self.search.draw(@src(), self.count, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search prefabs", .in_row = beside_title, .under_title = !beside_title });
    }

    /// One prefab: its glyph, its name over its file and usage, and Place.
    /// True when Place was pressed. A press on the rest of the row starts a
    /// possible drag out (`followDrag`).
    fn drawRow(self: *PrefabsSheet, row: *const Row, index: usize, position: usize) bool {
        const theme = ds.tokens.current;
        const height = layout.snap(row_height);
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = index,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
            .padding = .{ .x = layout.snap(layout.text_inset) },
            .background = self.drag_row == index,
            .color_fill = .{ .color = theme.accentSoft() },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .tag = rowTag(index),
        });
        const rect = line.data().borderRectScale().r;
        self.search.mark(position, line.data());
        glyph(index, row.problem_len == 0);
        {
            // Long words are cut, so that Place keeps its room.
            var words = dvui.box(@src(), .{ .dir = .vertical }, .{
                .id_extra = index,
                .expand = .horizontal,
                .max_size_content = .{ .w = layout.snap(layout.name_least), .h = dvui.max_float_safe },
                .gravity_y = 0.5,
            });
            defer words.deinit();
            // ⚠ No label padding: two padded lines are taller than the row,
            // and the second was cut in half (seen in the 1.75 fixture).
            dvui.labelNoFmt(@src(), row.name(), .{ .ellipsize = true }, .{
                .id_extra = index,
                .expand = .horizontal,
                .padding = .{},
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            });
            var usage_buffer: [96]u8 = undefined;
            var line_buffer: [max_path_len + 100]u8 = undefined;
            const second = std.fmt.bufPrint(&line_buffer, "{s} · {s}", .{ row.path(), usageText(&usage_buffer, row) }) catch row.path();
            dvui.labelNoFmt(@src(), second, .{ .ellipsize = true }, .{
                .id_extra = index,
                .expand = .horizontal,
                .padding = .{},
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (row.problem_len > 0) theme.destructive else theme_dvui.onGlass(.weak) },
            });
        }
        const placed = ds.iconButton(@src(), "prefabs_place", ds.icons.plus)
            .idExtra(index)
            .tag(placeTag(index))
            .disabled(row.problem_len > 0)
            .variant(.ghost)
            .size(.sm)
            .gravityY(0.5)
            .draw();
        // After the Place button has had its press: anything else on the row
        // is where a drag out starts. A broken prefab cannot be dragged.
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            if (mouse.action != .press or mouse.button != .left) continue;
            if (!rect.contains(mouse.p) or row.problem_len > 0) continue;
            self.drag_row = index;
            self.drag_start = mouse.p;
            self.dragging = false;
            self.pointer = mouse.p;
        }
        // Captures the press, so the motion and the release come back here
        // wherever the pointer goes — and the picture never sees them as a
        // pick.
        _ = dvui.clickedEx(line.data(), .{});
        line.deinit();
        return placed;
    }

    /// **The drag out**: motion past the slop makes the pressed row a drag;
    /// its release outside the sheet is a drop there, inside it nothing.
    fn followDrag(self: *PrefabsSheet) ?Outcome {
        const row = self.drag_row orelse return null;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            const mouse = event.evt.mouse;
            switch (mouse.action) {
                .motion => {
                    self.pointer = mouse.p;
                    if (!self.dragging and isDrag(self.drag_start, mouse.p)) self.dragging = true;
                },
                .release => {
                    if (mouse.button != .left) continue;
                    const was_drag = self.dragging or isDrag(self.drag_start, mouse.p);
                    self.cancelDrag();
                    if (!was_drag or self.rect.contains(mouse.p)) return null;
                    return .{ .drop = .{ .row = row, .point = mouse.p } };
                },
                else => {},
            }
        }
        return null;
    }
};

/// What the search reads of a prefab.
fn entryOf(row: *const Row) list_find.Entry {
    return .{ .name = row.name(), .place = row.path(), .about = row.problem() };
}

/// A row: a name over a second line, both in the small face.
const row_height: f32 = 44;

fn glyph(index: usize, loads: bool) void {
    const source = ds.Source.namedIcon("prefabs_row_glyph", ds.icons.component);
    const resolved = source.resolveToTvg() orelse return;
    const size = layout.snap(ds.tokens.current.icon_sm);
    const color = if (loads) ds.tokens.current.accent else theme_dvui.onGlass(.weak);
    dvui.icon(@src(), resolved.name, resolved.bytes, .{
        .fill_color = .{ .color = color },
        .stroke_color = .{ .color = color },
    }, .{
        .id_extra = index,
        .min_size_content = .{ .w = size, .h = size },
        .gravity_y = 0.5,
    });
}

test {
    _ = @import("prefabs_sheet_tests.zig");
    // The drawer's card and the both-pane scenarios live beside the sheet.
    _ = @import("prefab_card.zig");
}
