//! **What is wrong with a screen, and what to write instead** (docs/UI.md -> "Checking
//! every screen"): what the lint measures (`dump.zig`), words that do not stand out or lie
//! on each other, letters the font has none of, and what a pad never comes to
//! (`reach.zig`). The same thing wrong in several windows and languages is one fault, told
//! as it is where it is worst.
//!
//! What is to be written is in the screen file's own pixels, those at 1080p, so that it can
//! go into the file as it stands.
const std = @import("std");
const button_run = @import("button_run.zig");
const components = @import("../components/mod.zig");
const ui_common = @import("../components/ui_common.zig");
const contrast = @import("contrast.zig");
const dump = @import("dump.zig");
const fonts_mod = @import("fonts.zig");
const graphemes = @import("graphemes.zig");
const layout = @import("layout.zig");
const navigation = @import("navigation.zig");
const popup = @import("popup.zig");
const reach = @import("reach.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const bidi = @import("bidi.zig");
const text_lines = @import("text_lines.zig");
const theme_mod = @import("theme.zig");

const Allocator = std.mem.Allocator;
const Color = theme_mod.Color;
const Entity = sparse_set.Entity;
const Node = layout.Node;
const Rect = layout.Rect;
const World = layout.World;
const Error = Allocator.Error;

/// The names are those `screen_layout`'s findings have, where it has them.
pub const Rule = enum {
    /// It goes past what it is in, or the window.
    contained,
    /// Words on words, or one thing to press on another.
    overlap,
    /// Its words have less room than they need.
    clipped,
    /// Too small for a finger.
    hit_target,
    /// Words that do not stand out from what is behind them.
    contrast,
    /// Letters the font does not have.
    letters,
    /// A pad never comes to it, or never away from it.
    pad,
    /// A screen that takes the player's hands and offers no way out.
    dead_end,
    /// A screen that never comes up, because its file cannot be read.
    broken,

    /// Whether it keeps somebody from playing, and is not only hard on them.
    pub fn isError(self: Rule) bool {
        return self != .hit_target and self != .contrast;
    }
};

/// One screen as it is laid out in one window and one language.
pub const Look = struct {
    world: *const World,
    nodes: []const Node,
    theme: *const theme_mod.Theme,
    fonts: *fonts_mod.Fonts,
    /// Screen pixels for one of the file's.
    scale: f32,
    /// The places of its window and its language among those that are tried.
    window: u5 = 0,
    language: u6 = 0,
};

pub const Fault = struct {
    rule: Rule,
    /// The widget it is about, and how many more it is the same with.
    widget: []const u8,
    others: usize = 0,
    message: []const u8 = "",
    /// What to write instead.
    fix: []const u8 = "",
    /// In which of the windows and languages.
    windows: u32 = 0,
    languages: u64 = 0,

    key: u64,
    worst: f32 = 0,
    entities: std.ArrayList(Entity) = .empty,
    /// Of `letters`: which.
    missing: std.ArrayList(u21) = .empty,
};

/// Pixels on the screen that nobody sees.
const tolerance: f32 = 1;
const finger = layout.finger;

pub const Report = struct {
    /// Everything that is told lives here.
    arena: Allocator,
    /// What is only measured, for as long as one look takes.
    scratch: Allocator,
    faults: std.ArrayList(Fault) = .empty,

    /// Everything but what a pad does.
    pub fn judge(self: *Report, given: *const Look) Error!void {
        var measured = std.heap.ArenaAllocator.init(self.scratch);
        defer measured.deinit();
        var look = given.*;
        look.nodes = try inLines(measured.allocator(), given);
        try self.judgeLint(measured.allocator(), &look);
        try self.judgeOverlaps(measured.allocator(), &look);
        for (look.nodes, 0..) |*node, index| {
            try self.judgeContrast(&look, index);
            try self.judgeLetters(&look, node);
        }
    }

    /// The nodes with every line of words where it is drawn, in its own font: the layout
    /// leaves that to the painter where nothing else goes by it.
    fn inLines(arena: Allocator, look: *const Look) Error![]const Node {
        const nodes = try arena.dupe(Node, look.nodes);
        for (nodes) |*node| {
            if (node.text.len == 0 or node.words_apart or node.runs.len != 0) continue;
            const box = if (node.content.w > 0 and node.content.h > 0) node.content else node.rect;
            const face = look.fonts.find(node.font, node.bold);
            node.text_size = layout.drawnSize(node.text_size);
            var lines: std.ArrayList(text_lines.Line) = .empty;
            const turns = look.theme.draws_as_written and bidi.isNeeded(node.text);
            try text_lines.wrapAs(arena, face, node.text, node.text_size, if (node.wrap) box.w else std.math.inf(f32), turns, &lines);
            const tall = face.lineHeight(node.text_size);
            const runs = try arena.alloc(layout.Run, lines.items.len);
            const top = box.y - node.rect.y + @max(0, (box.h - tall * @as(f32, @floatFromInt(runs.len))) / 2);
            for (lines.items, runs, 0..) |line, *run, index| run.* = .{
                .text = line.of(node.text),
                .x = box.x - node.rect.x + @max(box.w - line.width, 0) * node.align_x,
                .y = top + tall * @as(f32, @floatFromInt(index)),
                .w = line.width,
            };
            node.runs = runs;
        }
        return nodes;
    }

    /// The same faults with what is worst first, and what comes first on the screen. One
    /// change that mends several is told once, with the first of them.
    pub fn sorted(self: *Report) Error![]const Fault {
        std.mem.sort(Fault, self.faults.items, {}, isBefore);
        var kept: usize = 0;
        for (self.faults.items) |fault| {
            const same = for (self.faults.items[0..kept]) |*known| {
                if (isMendedWith(known, &fault)) break known;
            } else {
                self.faults.items[kept] = fault;
                kept += 1;
                continue;
            };
            for (fault.entities.items) |entity| {
                if (std.mem.indexOfScalar(Entity, same.entities.items, entity) == null) try same.entities.append(self.arena, entity);
            }
            same.others = same.entities.items.len - 1;
        }
        self.faults.shrinkRetainingCapacity(kept);
        return self.faults.items;
    }

    fn isMendedWith(one: *const Fault, other: *const Fault) bool {
        return one.rule == other.rule and one.windows == other.windows and one.languages == other.languages and std.mem.eql(u8, one.fix, other.fix);
    }

    fn isBefore(_: void, left: Fault, right: Fault) bool {
        if (left.rule.isError() != right.rule.isError()) return left.rule.isError();
        return false;
    }

    // --- what the lint measures -----------------------------------------------------

    fn judgeLint(self: *Report, arena: Allocator, look: *const Look) Error!void {
        const findings = dump.lintNodes(arena, look.nodes, "") catch return error.OutOfMemory;
        for (findings.items) |finding| {
            const index: usize = finding.src_line;
            switch (finding.rule) {
                .contained => try self.tellContained(look, index),
                .clipped => try self.tellClipped(look, index),
                .hit_target => try self.tellTarget(look, index),
                // `judgeOverlaps` says which of them matter: a number stands on its picture on purpose.
                else => {},
            }
        }
    }

    fn tellContained(self: *Report, look: *const Look, index: usize) Error!void {
        const node = &look.nodes[index];
        const parent = &look.nodes[node.parent orelse return];
        // It may go into the air a panel has round what it holds: that is no fault to see.
        const over = pastOf(node.rect, if (parent.scroll == .none) parent.rect else parent.content);
        var side: usize = 0;
        for (over, 0..) |by, at| if (by > over[side]) {
            side = at;
        };
        if (over[side] <= tolerance) return;
        const far = @ceil(over[side] / look.scale);
        const is_across = side < 2;
        const panel = look.world.getComponent(parent.entity, components.Panel);
        if (parent.kind == .panel) switch (panel.?.layout) {
            .absolute => {},
            .row => if (is_across) return self.tellFull(look, node.parent.?, true),
            .column, .grid => if (!is_across) return self.tellFull(look, node.parent.?, false),
        };
        const fault = try self.tell(look, node, .contained, keyOf(node, null), far) orelse return;
        const edge = ([_][]const u8{ "left", "right", "top", "lower" })[side];
        fault.message = if (parent.kind == .screen)
            try self.words("goes {d} px past the {s} edge of the window", .{ far, edge })
        else
            try self.words("goes {d} px past the {s} edge of {s}", .{ far, edge, try self.nameOf(look, parent) });

        const component = componentOf(look, node);
        if (isMade(look, node) or node.part == .window_button) {
            fault.fix = try self.words("in its {s}: {f}", .{ component, biggerBy(look, node, if (is_across) .{ far, 0 } else .{ 0, far }) });
            return;
        }
        const room = if (is_across) parent.content.w else parent.content.h;
        const need = if (is_across) node.rect.w else node.rect.h;
        if (need > room + tolerance or parent.kind == .panel and panel.?.layout != .absolute) {
            if (is_across and isTooLong(node, room)) {
                fault.fix = try self.words("in its {s}: {s}", .{ component, fewerWords(look, node) });
                return;
            }
            const mode = if (is_across) "width_mode" else "height_mode";
            // What fills is never smaller than its own size.
            var size = boxOf(look, node.entity).size;
            const least = @floor(room / look.scale);
            const lane: usize = if (is_across) 0 else 1;
            fault.fix = if (size[lane] <= least) try self.words("in its {s}: \"{s}\": \"fill\"", .{ component, mode }) else smaller: {
                size[lane] = least;
                break :smaller try self.words("in its {s}: \"{s}\": \"fill\", {f}", .{ component, mode, Size{ .size = .{ size[0], size[1] } } });
            };
            return;
        }
        const box = boxOf(look, node.entity);
        const back = @ceil(pastOf(node.rect, parent.content)[side] / look.scale);
        const away: f32 = if (side == 0 or side == 2) back else -back;
        fault.fix = try self.words("in its {s}: {f}", .{ component, Offset{ .offset = if (is_across) .{ box.offset[0] + away, box.offset[1] } else .{ box.offset[0], box.offset[1] + away } } });
    }

    /// How far `rect` goes past the left, right, upper and lower edge of `room`.
    fn pastOf(rect: Rect, room: Rect) [4]f32 {
        return .{ room.x - rect.x, rect.right() - room.right(), room.y - rect.y, rect.bottom() - room.bottom() };
    }

    /// A row, a column or a grid with more in it than it has room for.
    fn tellFull(self: *Report, look: *const Look, index: usize, is_across: bool) Error!void {
        const panel = &look.nodes[index];
        var first: f32 = std.math.floatMax(f32);
        var last: f32 = -std.math.floatMax(f32);
        for (look.nodes) |*node| {
            if (node.parent != index or node.over or node.leaves or node.kind == .part) continue;
            first = @min(first, if (is_across) node.rect.x else node.rect.y);
            last = @max(last, if (is_across) node.rect.right() else node.rect.bottom());
        }
        const need = @ceil((last - first) / look.scale);
        const room = @floor((if (is_across) panel.content.w else panel.content.h) / look.scale);
        const fault = try self.tell(look, panel, .contained, keyOf(panel, null), need - room) orelse return;
        fault.message = try self.words("what is in it is {d} px {s}, and it has room for {d}", .{ need, if (is_across) "wide" else "tall", room });
        const box = boxOf(look, panel.entity);
        const mode = if (is_across) box.width_mode else box.height_mode;
        const scrolls = if (is_across) "horizontal" else "vertical";
        const lane: usize = if (is_across) 0 else 1;
        var size = [2]f32{ box.size[0], box.size[1] };
        size[lane] = roomy(size[lane] + need - room);
        fault.fix = if (mode == .pixels and size[lane] <= roomFor(look, index, lane))
            try self.words("in its Panel: \"scroll\": \"{s}\", or {f}", .{ scrolls, Size{ .size = size } })
        else
            try self.words("in its Panel: \"scroll\": \"{s}\", or a smaller \"gap\" and \"padding\"", .{scrolls});
    }

    fn tellClipped(self: *Report, look: *const Look, index: usize) Error!void {
        const node = &look.nodes[index];
        const measured = dump.wordsOf(node);
        const is_wide = measured[0] - node.content.w > tolerance;
        // A box is a whole number of pixels in every window, so at another size it reads as
        // up to one more or less than its file says.
        const need = @ceil((if (is_wide) measured[0] else measured[1]) / look.scale);
        const has = @floor(@max(if (is_wide) node.content.w else node.content.h, 0) / look.scale);
        const by = need - has;
        const fault = try self.tell(look, node, .clipped, keyOf(node, null), by) orelse return;
        fault.message = try self.words("{s}\"{f}\" is {d} px {s} and has {d}", .{
            kindOfPiece(node),
            Short{ .text = node.text },
            need,
            if (is_wide) "wide" else "tall",
            has,
        });

        const box = boxOf(look, node.entity);
        const component = componentOf(look, node);
        const widest = roomFor(look, wholeOf(look, index), 0);
        if (isMade(look, node)) {
            const by_both: [2]f32 = if (is_wide) .{ by, 0 } else .{ 0, by };
            const bigger = biggerBy(look, node, by_both);
            fault.fix = if (is_wide and bigger.size[0] > widest)
                try self.words("in its {s}: shorter words", .{component})
            else
                try self.words("in its {s}: {f}, or shorter words", .{ component, bigger });
            return;
        }
        if (is_wide) {
            const shares = if (look.world.getComponent(node.entity, components.Tabs)) |tabs| @as(f32, @floatFromInt(@max(tabs.tab_count, 1))) else 1;
            // Wider than what it is in helps nobody, and neither does as wide as its words.
            const wanted = switch (box.width_mode) {
                .pixels => roomy(box.size[0] + by * (if (node.part == .none) 1 else shares)),
                .percent, .fill => if (node.part == .none) need + @max(node.rect.w - node.content.w, 0) / look.scale else 0,
                .fit => 0,
            };
            fault.fix = if (wanted > widest) try self.words("in its {s}: {s}", .{ component, fewerWords(look, node) }) else switch (box.width_mode) {
                .pixels => if (node.part == .none)
                    try self.words("in its {s}: \"width_mode\": \"fit\", or {f}", .{ component, Size{ .size = .{ roomy(box.size[0] + by), box.size[1] } } })
                else
                    try self.words("in its {s}: {f}", .{ component, Size{ .size = .{ roomy(box.size[0] + by * shares), box.size[1] } } }),
                .percent, .fill => if (node.part == .none)
                    try self.words("in its {s}: \"width_mode\": \"fit\", or a smaller \"text_size\"", .{component})
                else
                    try self.words("in its {s}: a smaller \"text_size\", or shorter words", .{component}),
                .fit => try self.words("more room in {s}, or shorter words", .{try self.parentName(look, node)}),
            };
            return;
        }
        // Rows are as tall as their list says, whatever is in them.
        fault.fix = if (rowHeightOf(look, node)) |tall|
            try self.words("in its List: \"row_height\": {d}", .{roomy(tall + by)})
        else if (box.height_mode == .pixels)
            try self.words("in its {s}: \"height_mode\": \"fit\", or {f}", .{ component, Size{ .size = .{ box.size[0], roomy(need) } } })
        else
            try self.words("in its {s}: \"height_mode\": \"fit\"", .{component});
    }

    fn tellTarget(self: *Report, look: *const Look, index: usize) Error!void {
        const node = &look.nodes[index];
        const least = @min(node.rect.w, node.rect.h);
        const fault = try self.tell(look, node, .hit_target, keyOf(node, null), finger - least) orelse return;
        fault.message = try self.words("{s}is {d} x {d} pixels on the screen there, and a finger needs {d} x {d}", .{ try self.pieceOf(node), @round(node.rect.w), @round(node.rect.h), finger, finger });
        const need = @ceil(finger / look.scale);
        const has = [2]f32{ node.rect.w / look.scale, node.rect.h / look.scale };
        const component = componentOf(look, node);
        fault.fix = switch (node.part) {
            // As tall as the theme's buttons nearly are, and as its words are.
            .option => try self.words("in project.json, \"theme\": {{\"button_height\": {d}}}", .{@ceil(need / popup.line_share)}),
            // It is always tall enough.
            .header_cell => try self.words("in that column of its {s}: \"width\": {d}", .{ component, need }),
            .row => try self.rowFix(look, node, .{ has[0] < need, has[1] < need }, need),
            else => if (isMade(look, node))
                try self.words("in its {s}: {f}", .{ component, biggerBy(look, node, .{ @max(need - has[0], 0), @max(need - has[1], 0) }) })
            else made: {
                const box = boxOf(look, node.entity);
                break :made try self.words("in its {s}: {f}", .{ component, Size{ .size = .{
                    if (has[0] < need and box.width_mode == .pixels) need else box.size[0],
                    if (has[1] < need) need else box.size[1],
                } } });
            },
        };
    }

    /// A row is as tall as its list says or as the widget it is made of, and a cell of a
    /// grid is as wide as that too.
    fn rowFix(self: *Report, look: *const Look, node: *const Node, is_less: [2]bool, need: f32) Error![]const u8 {
        const list = look.world.getComponent(node.entity, components.List) orelse return "";
        const own = if (list.row_height > 0 and is_less[1]) try self.words("in its List: \"row_height\": {d}", .{need}) else "";
        if (own.len != 0 and !is_less[0]) return own;
        const children = look.world.getChildren(node.entity) orelse &.{};
        if (children.len == 0) return self.words("in its List: \"row_height\": {d}", .{need});
        const kind = layout.kindOf(look.world, children[0]) orelse return own;
        const size = (layout.boxOf(look.world, children[0]) orelse ui_common.Box{}).size;
        const box = Size{ .size = .{ if (is_less[0]) need else size[0], if (is_less[1]) need else size[1] } };
        return self.words("{s}{s}in {s}, the {s} it is made of: {f}", .{ own, if (own.len != 0) ", and " else "", look.world.getName(children[0]) orelse "", kind.componentName(), box });
    }

    // --- what lies on what ----------------------------------------------------------

    const Two = struct { under: usize, over: usize };
    const What = enum { words, presses };

    fn judgeOverlaps(self: *Report, arena: Allocator, look: *const Look) Error!void {
        const nodes = look.nodes;
        const inks = try arena.alloc(?Rect, nodes.len);
        for (nodes, inks) |*node, *ink| ink.* = inkOf(node);
        for (nodes, 0..) |*over, at| {
            if (over.is_ghost or over.leaves) continue;
            for (nodes[0..at], 0..) |*under, before| {
                if (under.is_ghost or under.leaves or under.over != over.over or under.entity == over.entity) continue;
                const is_pressed = under.focusable and over.focusable and !under.tells and !over.tells;
                const shared = if (is_pressed)
                    seenOf(under).meet(seenOf(over))
                else words: {
                    const lower = inks[before] orelse continue;
                    break :words lower.meet(inks[at] orelse continue);
                };
                if (shared.w <= tolerance or shared.h <= tolerance) continue;
                // The air over and under letters may be shared.
                if (!is_pressed and shared.h <= 0.25 * @min(under.text_size, over.text_size)) continue;
                if (!is_pressed and isHidden(nodes, before, at, shared)) continue;
                const two = branchesOf(nodes, before, at) orelse continue;
                // Side by side in a row, words only meet where some have too little room.
                if (!is_pressed and isLaidOut(look, two.over)) continue;
                try self.tellOverlap(look, two, shared, if (is_pressed) .presses else .words);
            }
        }
    }

    fn tellOverlap(self: *Report, look: *const Look, two: Two, shared: Rect, what: What) Error!void {
        const under = &look.nodes[two.under];
        const over = &look.nodes[two.over];
        const is_across = shared.w < shared.h;
        const by = @ceil(@min(shared.w, shared.h) / look.scale) + 1;
        const fault = try self.tell(look, over, .overlap, keyOf(over, under), by) orelse return;
        const other = try self.nameOf(look, under);
        fault.message = switch (what) {
            .words => try self.words("its words are {d} px on those of {s}", .{ by, other }),
            .presses => try self.words("lies {d} px on {s}, where a press is of whichever is on top", .{ by, other }),
        };
        if (isMade(look, over)) {
            fault.fix = try self.words("in its {s}: {f}", .{ componentOf(look, over), biggerBy(look, over, if (is_across) .{ by, 0 } else .{ 0, by }) });
            return;
        }
        const box = boxOf(look, over.entity);
        const is_after = if (is_across) over.rect.x >= under.rect.x else over.rect.y >= under.rect.y;
        const away = if (is_after) by else -by;
        fault.fix = try self.words("in its {s}: {f}", .{ componentOf(look, over), Offset{ .offset = if (is_across) .{ box.offset[0] + away, box.offset[1] } else .{ box.offset[0], box.offset[1] + away } } });
    }

    // --- what can be read -----------------------------------------------------------

    fn judgeContrast(self: *Report, look: *const Look, index: usize) Error!void {
        const node = &look.nodes[index];
        if (!node.enabled or node.leaves) return;
        const ink = inkOf(node) orelse return;
        const behind = behindOf(look.nodes, index, ink);
        const is_large = node.text_size / look.scale >= @as(f32, if (node.bold) contrast.large_px * 0.75 else contrast.large_px);
        const least: f32 = if (behind.has_bar) contrast.least_on_bar else if (is_large) contrast.least_large else contrast.least;
        const has, const on = behind.worstOf(node);
        if (has >= least - 0.05) return;
        const key = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.asBytes(&node.text_color)), std.mem.asBytes(&behind.halves));
        const fault = try self.tell(look, node, .contrast, key, least - has) orelse return;
        fault.message = try self.words("{s}its words, {f} on {f}, have a contrast of {d:.1}, and {d} is the least that is easy to read", .{ try self.pieceOf(node), Hex{ .color = node.text_color }, Hex{ .color = on }, has, least });
        const role = for ([_][]const u8{ "text", "background", "surface", "accent", "#ffffff", "#000000" }) |candidate| {
            var tried = node.*;
            tried.text_color = look.theme.color(candidate, "text");
            if (behind.worstOf(&tried)[0] >= least) break candidate;
        } else null;
        fault.fix = if (isMade(look, node) or role == null)
            try self.behindFix(look, node, on, least)
        else if (ownColor(look, node)) |field|
            try self.words("in its {s}: \"{s}\": \"{s}\"", .{ componentOf(look, node), field, role.? })
        else
            try self.words("in project.json, \"theme\": {{\"styles\": {{\"{s}\": {{\"color\": \"{s}\"}}}}}}", .{ styleOf(node), role.? });
    }

    /// Where no colour of the words will do, or none can be given: another one behind them.
    fn behindFix(self: *Report, look: *const Look, node: *const Node, on: Color, least: f32) Error![]const u8 {
        if (!isMade(look, node) and node.kind == .text) return "in its Text: \"outline\": 2, which is dark around light words and the other way round";
        const role = for ([_][]const u8{ "accent", "surface", "background", "danger", "muted" }) |name| {
            if (contrast.ratio(look.theme.color(name, "surface"), on) < 1.01) break name;
        } else "surface";
        return self.words("in project.json, \"theme\": {{\"{s}\": \"{f}\"}}", .{ role, Hex{ .color = contrast.awayFrom(on, node.text_color, least) } });
    }

    fn judgeLetters(self: *Report, look: *const Look, node: *const Node) Error!void {
        if (node.text.len == 0 or node.words_apart or node.leaves) return;
        const face = look.fonts.find(node.font, node.bold);
        if (!std.unicode.utf8ValidateSlice(node.text)) return;
        var fault: ?*Fault = null;
        var runs = button_run.iterate(node.text);
        while (runs.next()) |run| {
            // The picture of a button is drawn, and is no letter of a font.
            var rest = std.unicode.Utf8View.initUnchecked(if (run == .words) run.words else continue).iterator();
            while (rest.nextCodepoint()) |codepoint| {
                if (!graphemes.isDrawn(codepoint) or face.glyph(codepoint).index != 0) continue;
                const held = fault orelse known: {
                    const name = if (node.font.len == 0) "sans" else node.font;
                    const found = try self.hold(look, node, .letters, std.hash.Wyhash.hash(1, name));
                    fault = found;
                    break :known found;
                };
                if (std.mem.indexOfScalar(u21, held.missing.items, codepoint) != null) continue;
                try held.missing.append(self.arena, codepoint);
            }
        }
        const held = fault orelse return;
        const name = if (node.font.len == 0) "sans" else node.font;
        held.message = try self.words("its font {s} has no {f}, and a box stands for each", .{ name, Some{ .letters = held.missing.items } });
        const builtin = look.fonts.find("sans", node.bold);
        const has_builtin = for (held.missing.items) |codepoint| {
            if (builtin.glyph(codepoint).index == 0) break false;
        } else true;
        held.fix = if (has_builtin)
            "\"font\": \"sans\", which has them, or another font with them in assets/fonts"
        else
            "a font that has them, in assets/fonts, as \"font\" in project.json or in the theme's style";
    }

    // --- with a pad -----------------------------------------------------------------

    /// What the walk of the whole screen found; `look` is the layout it ended with.
    pub fn judgeReach(self: *Report, look: *const Look, found: *const reach.Found) Error!void {
        for (found.missed) |missed| {
            const node = &look.nodes[missed.index];
            const fault = try self.tell(look, node, .pad, keyOf(node, null), 1) orelse continue;
            const nearest = &look.nodes[
                missed.nearest orelse {
                    fault.message = "no direction leads to it with a pad or the arrow keys";
                    fault.fix = "one column or row, a Panel with \"layout\": \"column\", around everything that is pressed";
                    continue;
                }
            ];
            const name = try self.nameOf(look, nearest);
            fault.message = try self.words("no direction leads to it with a pad or the arrow keys; the nearest they come to is {s}", .{name});
            fault.fix = try self.inLine(look, node, nearest, missed.way);
        }
        const start = found.start orelse return;
        for (found.stuck) |stop| {
            const at = nodeOf(look.nodes, stop) orelse continue;
            const node = &look.nodes[at];
            const fault = try self.tell(look, node, .pad, keyOf(node, null), 1) orelse continue;
            const first = try self.nameOf(look, &look.nodes[nodeOf(look.nodes, start) orelse at]);
            fault.message = try self.words("once a pad or the arrow keys come to it, no direction leads back to {s}, where the screen begins", .{first});
            // What changes its value with two of them is left by the other two.
            const slider = look.world.getComponent(node.entity, components.Slider);
            const is_upright = if (slider) |bar| bar.direction == .bottom_to_top or bar.direction == .top_to_bottom else false;
            const begin = try self.standsAs(look, &look.nodes[nodeOf(look.nodes, start) orelse at]);
            fault.fix = try self.words("one Panel with \"layout\": \"{s}\" around it and {s}", .{ if (is_upright) "row" else "column", begin });
        }
    }

    /// Where a widget is to stand so that a direction leads to it from `other`.
    fn inLine(self: *Report, look: *const Look, node: *const Node, other: *const Node, way: navigation.Direction) Error![]const u8 {
        const is_beside = way == .left or way == .right;
        const parent = if (node.parent) |index| look.world.getComponent(look.nodes[index].entity, components.Panel) else null;
        const is_free = node.part == .none and node.parent == other.parent and (parent == null or parent.?.layout == .absolute);
        if (!is_free) return self.words("one Panel with \"layout\": \"{s}\" around it and {s}", .{ if (is_beside) "row" else "column", try self.standsAs(look, other) });
        const from = navigation.middle(node);
        const to = navigation.middle(other);
        const box = boxOf(look, node.entity);
        const by = [2]f32{ @round((to[0] - from[0]) / look.scale), @round((to[1] - from[1]) / look.scale) };
        return self.words("in its {s}: {f}, in line with {s}", .{
            componentOf(look, node),
            Offset{ .offset = if (is_beside) .{ box.offset[0], box.offset[1] + by[1] } else .{ box.offset[0] + by[0], box.offset[1] } },
            try self.nameOf(look, other),
        });
    }

    /// One nobody can leave, or that offers nothing to press.
    pub fn deadEnd(self: *Report, look: *const Look, message: []const u8, fix: []const u8) Error!void {
        const root: *const Node = if (look.nodes.len != 0) &look.nodes[0] else return;
        const fault = try self.tell(look, root, .dead_end, 0, 1) orelse return;
        fault.message = try self.arena.dupe(u8, message);
        fault.fix = try self.arena.dupe(u8, fix);
    }

    // --- the telling ----------------------------------------------------------------

    /// The fault this is, with where it is noted; null when it was already told as it is
    /// somewhere where it is as bad.
    fn tell(self: *Report, look: *const Look, node: *const Node, rule: Rule, key: u64, worst: f32) Error!?*Fault {
        // Less than a pixel of the file: there is nothing to say of it, and nothing to write.
        if (worst <= 0) return null;
        const fault = try self.hold(look, node, rule, key);
        if (worst <= fault.worst) return null;
        fault.worst = worst;
        return fault;
    }

    fn hold(self: *Report, look: *const Look, node: *const Node, rule: Rule, key: u64) Error!*Fault {
        const fault = for (self.faults.items) |*known| {
            if (known.rule == rule and known.key == key) break known;
        } else fresh: {
            try self.faults.append(self.arena, .{ .rule = rule, .key = key, .widget = try self.nameOf(look, node) });
            break :fresh &self.faults.items[self.faults.items.len - 1];
        };
        fault.windows |= @as(u32, 1) << look.window;
        fault.languages |= @as(u64, 1) << look.language;
        if (std.mem.indexOfScalar(Entity, fault.entities.items, node.entity) == null) {
            try fault.entities.append(self.arena, node.entity);
            fault.others = fault.entities.items.len - 1;
        }
        return fault;
    }

    fn words(self: *Report, comptime format: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    /// What a widget is called, and in the rows of which list it is.
    fn nameOf(self: *Report, look: *const Look, node: *const Node) Error![]const u8 {
        if (node.isInRow()) if (look.world.getName(node.list)) |list| {
            if (node.part == .cell) return self.words("{s} in a row of {s}", .{ titleOf(look, node), list });
            return if (node.entity == node.list) self.words("a row of {s}", .{list}) else self.words("{s} in a row of {s}", .{ node.name, list });
        };
        const name = if (isMade(look, node))
            look.world.getName(inFile(look.world, node.entity)) orelse ""
        else if (node.part == .header_cell) look.world.getName(node.entity) orelse "" else node.name;
        if (name.len == 0) return self.words("the {s} with id {d}", .{ componentOf(look, node), node.entity });
        return self.arena.dupe(u8, name);
    }

    /// What stands in the screen's file where a widget is drawn: of a row, its list.
    fn standsAs(self: *Report, look: *const Look, node: *const Node) Error![]const u8 {
        if (node.isInRow()) if (look.world.getName(node.list)) |list| return self.arena.dupe(u8, list);
        return self.nameOf(look, node);
    }

    fn parentName(self: *Report, look: *const Look, node: *const Node) Error![]const u8 {
        return if (node.parent) |index| self.nameOf(look, &look.nodes[index]) else "the window";
    }

    /// Which piece of its widget is meant, before what is said of it.
    fn pieceOf(self: *Report, node: *const Node) Error![]const u8 {
        return switch (node.part) {
            .tab, .option, .header_cell => self.words("{s}\"{f}\" ", .{ kindOfPiece(node), Short{ .text = node.text } }),
            else => kindOfPiece(node),
        };
    }
};

/// What stands over the column a cell of a table is in, as the player reads it.
fn titleOf(look: *const Look, cell: *const Node) []const u8 {
    for (look.nodes) |*node| {
        if (node.part == .header_cell and node.entity == cell.entity and std.mem.eql(u8, node.name, cell.name)) return node.text;
    }
    return cell.name;
}

fn kindOfPiece(node: *const Node) []const u8 {
    return switch (node.part) {
        .tab => "its tab ",
        .option => "its line ",
        .header_cell => "its column ",
        .title_bar => "its title ",
        .window_button => "the button in its title ",
        .empty => "what it says while it is empty ",
        else => "",
    };
}

// --- measuring --------------------------------------------------------------------------

/// What is behind a widget's words: where a bar behind them is empty and where it is full,
/// each as it is where the game's picture is black and where that is white.
const Behind = struct {
    halves: [2][2]Color = @splat(.{ .{ 0, 0, 0, 1 }, .{ 1, 1, 1, 1 } }),
    has_bar: bool = false,

    fn lay(self: *Behind, over: Color) void {
        for (&self.halves) |*half| layOn(half, over);
    }

    fn layOn(half: *[2]Color, over: Color) void {
        if (over[3] <= 0) return;
        for (half) |*color| color.* = contrast.laid(over, color.*);
    }

    /// How well a widget's words stand out, and from which colour: on the half of a bar where
    /// they do it least, and there as well as they can, since nobody knows the game's picture.
    fn worstOf(self: *const Behind, node: *const Node) struct { f32, Color } {
        var has: f32 = std.math.floatMax(f32);
        var on: Color = self.halves[0][0];
        for (&self.halves) |*half| {
            var ratios: [2]f32 = undefined;
            for (&ratios, half) |*ratio, color| ratio.* = contrast.ratio(contrast.laid(node.text_color, color), color);
            const at: usize = @intFromBool(ratios[1] > ratios[0]);
            if (ratios[at] >= has) continue;
            has = ratios[at];
            on = half[at];
        }
        if (node.outline >= 1) has = @max(has, contrast.ratio(node.text_color, node.outline_color));
        return .{ has, on };
    }
};

fn behindOf(nodes: []const Node, index: usize, ink: Rect) Behind {
    var behind = Behind{};
    const at = [2]f32{ ink.x + ink.w / 2, ink.y + ink.h / 2 };
    for (nodes[0 .. index + 1]) |*node| {
        if (node.leaves) continue;
        if (node.kind == .screen) {
            behind.lay(.{ 0, 0, 0, node.dim });
            continue;
        }
        if (!seenOf(node).holds(at[0], at[1])) continue;
        if (node.texture.len != 0 or node.model != null) {
            behind = .{};
            continue;
        }
        behind.lay(node.color);
        const filled = node.fill_rect.meet(ink);
        if (node.kind != .bar or filled.w <= 0 or filled.h <= 0) continue;
        Behind.layOn(&behind.halves[1], node.border_color);
        behind.has_bar = true;
    }
    return behind;
}

/// Where a widget's letters are, as far as they are seen.
fn inkOf(node: *const Node) ?Rect {
    if (node.text.len == 0 or node.words_apart or node.leaves or node.text_color[3] <= 0) return null;
    if (node.runs.len == 0) return null;
    var ink = Rect{ .x = std.math.floatMax(f32), .y = node.rect.y + node.runs[0].y };
    var right: f32 = 0;
    for (node.runs) |run| {
        ink.x = @min(ink.x, node.rect.x + run.x);
        right = @max(right, node.rect.x + run.x + run.w);
    }
    ink.w = right - ink.x;
    ink.h = node.runs[node.runs.len - 1].y - node.runs[0].y + node.text_size;
    if (node.clip) |clip| ink = ink.meet(clip);
    return if (ink.w <= 0 or ink.h <= 0) null else ink;
}

fn seenOf(node: *const Node) Rect {
    return if (node.clip) |clip| node.rect.meet(clip) else node.rect;
}

/// Whether something nobody sees through lies between one widget and another over it.
fn isHidden(nodes: []const Node, under: usize, over: usize, shared: Rect) bool {
    for (nodes[under + 1 .. over + 1]) |*node| {
        if (node.color[3] < 0.9 and node.texture.len == 0) continue;
        const rect = seenOf(node);
        if (rect.x <= shared.x and rect.y <= shared.y and rect.right() >= shared.right() and rect.bottom() >= shared.bottom()) return true;
    }
    return false;
}

/// The two that stand side by side in what both are in; null when one is in the other.
fn branchesOf(nodes: []const Node, under: usize, over: usize) ?Report.Two {
    var one = under;
    var other = over;
    // A parent comes before its children, so the later of two is never the parent.
    while (nodes[one].parent != nodes[other].parent) {
        if (one == other) return null;
        if (one > other) one = nodes[one].parent orelse return null else other = nodes[other].parent orelse return null;
        if (one == other) return null;
    }
    return .{ .under = @min(one, other), .over = @max(one, other) };
}

fn keyOf(node: *const Node, other: ?*const Node) u64 {
    var hasher = std.hash.Wyhash.init(2);
    std.hash.autoHash(&hasher, node.entity);
    std.hash.autoHash(&hasher, node.part);
    if (other) |under| {
        std.hash.autoHash(&hasher, under.entity);
        std.hash.autoHash(&hasher, under.part);
    }
    return hasher.final();
}

fn nodeOf(nodes: []const Node, stop: reach.Stop) ?usize {
    for (nodes, 0..) |*node, index| {
        if (node.focusable and node.entity == stop.spot.entity and node.piece == stop.spot.piece) return index;
    }
    return null;
}

/// The widget of the screen's file that something drawn is a piece of: the engine makes
/// several out of one `Setting`, `SaveSlots`, `LevelSelect`, `Credits` or `SettingsPage`.
fn inFile(world: *const World, entity: Entity) Entity {
    var at = entity;
    while (world.getParent(at)) |parent| : (at = parent) {
        inline for (.{ components.Setting, components.SaveSlots, components.LevelSelect, components.Credits, components.SettingsPage }) |Made| {
            if (world.hasComponent(parent, Made)) return parent;
        }
    }
    return entity;
}

fn isMade(look: *const Look, node: *const Node) bool {
    return inFile(look.world, node.entity) != node.entity;
}

fn boxOf(look: *const Look, entity: Entity) ui_common.Box {
    return layout.boxOf(look.world, inFile(look.world, entity)) orelse .{};
}

fn componentOf(look: *const Look, node: *const Node) []const u8 {
    const kind = layout.kindOf(look.world, inFile(look.world, node.entity)) orelse node.kind;
    return kind.componentName();
}

/// Whether what a widget is in puts it where it is, in a column, a row or a grid.
fn isLaidOut(look: *const Look, index: usize) bool {
    const parent = look.nodes[index].parent orelse return false;
    const panel = look.world.getComponent(look.nodes[parent].entity, components.Panel) orelse return false;
    return look.nodes[parent].part == .none and panel.layout != .absolute;
}

/// The theme's style that a piece of a widget takes its colours from.
fn styleOf(node: *const Node) []const u8 {
    return switch (node.part) {
        .tab => "tab",
        .option => "option",
        .header_cell => "list_header",
        .title_bar => "window_title",
        .window_button => "window_button",
        .empty => "hint",
        else => if (node.kind == .text) "text" else "button",
    };
}

/// The field a widget says its words' colour with; null for one that takes it from its style.
fn ownColor(look: *const Look, node: *const Node) ?[]const u8 {
    if (node.part != .none) return null;
    const kind = layout.kindOf(look.world, node.entity) orelse return null;
    return switch (kind) {
        .text => "color",
        .button, .toggle, .field => "text_color",
        else => null,
    };
}

/// So much of a line that it is known by.
const Short = struct {
    text: []const u8,

    pub fn format(self: Short, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.text.len <= 40) return out.writeAll(self.text);
        var end: usize = 40;
        while (end > 0 and self.text[end] & 0xC0 == 0x80) end -= 1;
        try out.print("{s}\u{2026}", .{std.mem.trimEnd(u8, self.text[0..end], " ")});
    }
};

// --- how it is written ------------------------------------------------------------------

const Size = struct {
    size: [2]f32,

    pub fn format(self: Size, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print("\"size\": [{d}, {d}]", .{ @ceil(self.size[0]), @ceil(self.size[1]) });
    }
};

/// The node of the whole widget that the one at `index` is a piece of.
fn wholeOf(look: *const Look, index: usize) usize {
    const made = inFile(look.world, look.nodes[index].entity);
    var at = index;
    while (true) {
        const node = &look.nodes[at];
        if (node.entity == made and (node.part == .none or node.part == .row)) return at;
        at = node.parent orelse return index;
    }
}

/// The most a widget can be across (lane 0) or down (1) in what it is in, in the file's pixels.
fn roomFor(look: *const Look, index: usize, lane: usize) f32 {
    var at = look.nodes[index].parent;
    while (at) |place| : (at = look.nodes[place].parent) {
        const around = &look.nodes[place];
        if (around.part == .none and around.kind != .screen) {
            if (if (lane == 0) around.scroll.isHorizontal() else around.scroll.isVertical()) break;
            const box = layout.boxOf(look.world, around.entity) orelse ui_common.Box{};
            // It grows with what is in it.
            if ((if (lane == 0) box.width_mode else box.height_mode) == .fit) continue;
        }
        return @ceil((if (lane == 0) around.content.w else around.content.h) / look.scale);
    }
    return std.math.floatMax(f32);
}

/// Whether its words go in one line that, with the air round it, is longer than `room`.
fn isTooLong(node: *const Node, room: f32) bool {
    if (node.wrap or node.text.len == 0) return false;
    return dump.wordsOf(node)[0] + @max(node.rect.w - node.content.w, 0) > room + tolerance;
}

/// What helps when there is no more room to give.
fn fewerWords(look: *const Look, node: *const Node) []const u8 {
    if (node.kind == .text) return "\"wrap\": true, or a smaller \"text_size\"";
    if (look.world.getComponent(node.entity, components.Tabs)) |tabs| if (tabs.way == .row) {
        return "\"way\": \"column\", a smaller \"text_size\", or shorter words";
    };
    return "a smaller \"text_size\", or shorter words";
}

/// How tall the rows of the list are that words stand in, when it is that and nothing in the
/// row that leaves them so little room; null otherwise.
fn rowHeightOf(look: *const Look, node: *const Node) ?f32 {
    if (!node.isInRow()) return null;
    const list = look.world.getComponent(node.list, components.List) orelse return null;
    if (list.row_height <= 0) return null;
    const is_row = node.entity == node.list or look.world.getParent(node.entity) == node.list;
    if (is_row or boxOf(look, node.entity).height_mode != .pixels) return list.row_height;
    return null;
}

/// A width a person would write: with a little to spare.
fn roomy(size: f32) f32 {
    return @ceil(size / 10) * 10;
}

/// The size of the one widget in the file that gives a piece of it `by` more pixels.
fn biggerBy(look: *const Look, node: *const Node, by: [2]f32) Size {
    const made = inFile(look.world, node.entity);
    const whole = for (look.nodes) |*other| {
        if (other.entity == made and other.part == .none) break other.rect;
    } else node.rect;
    var size = boxOf(look, node.entity).size;
    const shares = [2]f32{ whole.w / @max(node.rect.w, 1), whole.h / @max(node.rect.h, 1) };
    const has = [2]f32{ whole.w / look.scale, whole.h / look.scale };
    for (0..2) |lane| if (by[lane] > 0) {
        size[lane] = roomy(has[lane] + by[lane] * shares[lane]);
    };
    return .{ .size = .{ size[0], size[1] } };
}

const Offset = struct {
    offset: [2]f32,

    pub fn format(self: Offset, out: *std.Io.Writer) std.Io.Writer.Error!void {
        // A zero has no sign.
        try out.print("\"offset\": [{d}, {d}]", .{ @round(self.offset[0]) + 0, @round(self.offset[1]) + 0 });
    }
};

/// The first of many letters.
const Some = struct {
    letters: []const u21,

    const most: usize = 12;

    pub fn format(self: Some, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.letters[0..@min(self.letters.len, most)]) |letter| try out.print("{u}", .{letter});
        if (self.letters.len > most) try out.print(" and {d} more", .{self.letters.len - most});
    }
};

const Hex = struct {
    color: Color,

    pub fn format(self: Hex, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeByte('#');
        for (0..3) |lane| try out.print("{x:0>2}", .{@as(u8, @intFromFloat(@round(std.math.clamp(self.color[lane], 0, 1) * 255)))});
    }
};

test {
    _ = @import("screen_rules_tests.zig");
}
