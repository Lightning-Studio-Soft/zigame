//! **Rich text as rectangles** (docs/UI.md -> "Rich text"): a line with marks in it
//! (`rich.zig`) broken to fit its box, and a piece for every stretch that looks alike:
//! its words, its picture, the box of a style that has one, a link's line below it.
//!
//! It breaks where plain text does (`text_lines.zig`), with each stretch as wide and as
//! high as its own letters; what stands in one line stands on one baseline.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const bidi = @import("bidi.zig");
const font_metrics = @import("font_metrics.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const motion_layout = @import("motion_layout.zig");
const rich = @import("rich.zig");
const text_lines = @import("text_lines.zig");
const theme_mod = @import("theme.zig");
const view_mod = @import("view.zig");

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;

/// The style of a link where the theme has it, and what it is without one.
const link_style = "link";
/// A picture is this much of the height of the words round it.
const picture_share: f32 = 1;
/// A link's line below its words: how far down and how thick, of the letters' size.
const line_down: f32 = 0.12;
const line_share: f32 = 0.06;
/// The room beside words whose style has a box and says none, pixels at 1080p.
const box_edge: f32 = 6;

/// What one stretch is drawn with.
const Face = struct {
    /// Only its words' look counts.
    node: Node,
    metrics: font_metrics.Metrics,
    /// How high its line is, and how far its letters' foot is from the top of that.
    tall: f32,
    foot: f32,
    /// A picture's width, 0 for words.
    picture: f32 = 0,
    /// The room at each of its ends, inside its box.
    edge: f32 = 0,
    box: ?*const theme_mod.Style = null,
    spot: view_mod.Spot = .{},
};

const Piece = struct {
    start: u32,
    end: u32,
    level: u8 = 0,
    span: u32,
    x: f32 = 0,
    wide: f32 = 0,
    drawn: []const u8 = "",
};

const Row = struct {
    pieces: []Piece,
    wide: f32,
    tall: f32,
    foot: f32,
};

const Block = struct {
    line: rich.Line,
    faces: []Face,
    rows: []Row,
    wide: f32 = 0,
    tall: f32 = 0,
};

/// How big the words of a rich text are, broken to fit `room`.
pub fn naturalSize(pass: *Pass, node: *const Node, text: *const components.Text, room: f32) Error![2]f32 {
    return sizeOfWords(pass, node, try sourceOf(pass, node.entity, text), room);
}

/// The same of words that no `Text` holds, looking as `node` says.
pub fn sizeOfWords(pass: *Pass, node: *const Node, source: []const u8, room: f32) Error![2]f32 {
    const block = try arrange(pass, node, source, if (node.wrap) room else std.math.inf(f32));
    return .{ @ceil(block.wide), @ceil(block.tall) };
}

/// The line as it reads here, its marks still in it.
fn sourceOf(pass: *Pass, entity: sparse_set.Entity, text: *const components.Text) Error![]const u8 {
    const counter = motion_layout.counterOf(pass, entity);
    if (counter) |*found| pass.scope.counts = found;
    defer pass.scope.counts = null;
    return pass.richLine(text.getTemplate(), text.getText());
}

/// The pieces of the text that is node `index`, and what it says without its marks.
pub fn layoutPieces(pass: *Pass, text: *const components.Text, index: usize, depth: u16) Error!void {
    if (pass.options.arena == null) return;
    try layWords(pass, try sourceOf(pass, pass.out.items[index].entity, text), .{ .index = index, .box = pass.out.items[index].content, .depth = depth, .is_walked = text.visible });
}

/// Where words go: into `box`, as pieces of node `index`.
pub const Place = struct {
    index: usize,
    box: Rect,
    depth: u16,
    /// Keys and a pad come to its links.
    is_walked: bool = true,
};

/// The pieces of words that no `Text` holds.
pub fn layWords(pass: *Pass, source: []const u8, to: Place) Error!void {
    const index = to.index;
    const depth = to.depth;
    const owner = pass.out.items[index];
    const box = to.box;
    const block = try arrange(pass, &owner, source, if (owner.wrap) box.w else std.math.inf(f32));
    const held = &pass.out.items[index];
    held.text = try block.line.plain(pass.arena);
    held.cut = @max(block.wide - box.w, 0);
    held.text_width = block.wide;
    held.text_height = block.tall;
    // Like any words they end at their box, with room for what is drawn past a letter.
    const reach = owner.outline + owner.shadow;
    const edge = Rect{ .x = box.x - reach, .y = box.y - reach, .w = box.w + reach * 2, .h = box.h + reach * 2 };
    const outer = pass.clip;
    pass.clip = if (outer) |clip| clip.meet(edge) else edge;
    defer pass.clip = outer;

    var top = box.y + @max(0, (box.h - block.tall) / 2);
    // The first piece of a link is where the focus stands; it goes on with the others.
    var last_link: u16 = 0;
    for (block.rows) |row| {
        defer top += row.tall;
        if (top >= box.bottom()) break;
        const left = @round(box.x + @max(box.w - row.wide, 0) * owner.align_x);
        for (row.pieces) |piece| {
            const face = &block.faces[piece.span];
            const span = &block.line.spans[piece.span];
            const place = Rect{ .x = left + piece.x, .y = @round(top + row.foot - face.foot), .w = piece.wide, .h = face.tall };
            if (face.box) |style| try addBox(pass, index, depth, style, place);
            if (span.icon.len != 0) {
                try addPicture(pass, index, depth, face, span, place);
                continue;
            }
            var node = pieceOf(pass, index, depth, if (span.look.link != 0) .link else .words, place);
            wear(&node, &face.node);
            node.text = piece.drawn;
            node.wrap = false;
            node.align_x = 0;
            const runs = try pass.arena.alloc(layout.Run, 1);
            runs[0] = .{ .text = piece.drawn, .x = @round(left + piece.x + face.edge) - node.rect.x, .y = 0, .w = piece.wide - face.edge * 2 };
            node.runs = runs;
            // Whole pixels may have taken a part of one from its last letter.
            node.rect.w = @max(node.rect.w, @ceil(runs[0].x + runs[0].w));
            node.content = node.rect;
            if (span.look.link != 0) {
                const link = span.look.link;
                node.piece = link;
                node.leads_to = block.line.links[link - 1];
                node.focused = pass.isFocusOn(face.spot);
                node.focusable = to.is_walked and link != last_link;
                last_link = link;
                try addLine(pass, index, depth, &node, row.foot + top);
            }
            try pass.out.append(pass.allocator, node);
        }
    }
}

// ─── The pieces ──────────────────────────────────────────────────────────────

fn pieceOf(pass: *Pass, index: usize, depth: u16, part: layout.Part, place: Rect) Node {
    const owner = &pass.out.items[index];
    const rect = place.bounded().snapped();
    return .{
        .entity = owner.entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = part,
        .name = owner.name,
        .list = owner.list,
        .row = owner.row,
        .row_index = owner.row_index,
        .rect = rect,
        .content = rect,
        .clip = pass.clip,
        .enabled = owner.enabled,
    };
}

/// Take the look of another's words.
fn wear(node: *Node, from: *const Node) void {
    inline for (.{ "text_size", "text_color", "bold", "outline", "outline_color", "shadow", "font", "glow", "glow_color", "glow_strength" }) |name| {
        @field(node, name) = @field(from, name);
    }
}

fn addPicture(pass: *Pass, index: usize, depth: u16, face: *const Face, span: *const rich.Span, place: Rect) Error!void {
    var node = pieceOf(pass, index, depth, .picture, .{ .x = place.x + face.edge, .y = place.y, .w = face.picture, .h = face.tall });
    node.texture = span.icon;
    node.color = .{ 1, 1, 1, face.node.text_color[3] };
    try pass.out.append(pass.allocator, node);
}

/// What stands behind the words of a style with a box of its own: a key's cap, a tag.
fn addBox(pass: *Pass, index: usize, depth: u16, style: *const theme_mod.Style, place: Rect) Error!void {
    var node = pieceOf(pass, index, depth, .box, place);
    look_mod.applyBox(&node, pass.options.theme, pass.scale, .{}, style, "none");
    try pass.out.append(pass.allocator, node);
}

fn addLine(pass: *Pass, index: usize, depth: u16, words_of: *const Node, foot: f32) Error!void {
    const thick = @max(@round(words_of.text_size * line_share), 1);
    var line = pieceOf(pass, index, depth, .underline, .{
        .x = words_of.rect.x,
        .y = @round(foot + words_of.text_size * line_down),
        .w = words_of.rect.w,
        // The focus is told by a thicker line where the theme says nothing else.
        .h = if (words_of.focused and pass.options.theme.styleIn(link_style, .focus) == null) thick * 2 else thick,
    });
    line.color = if (words_of.focused and pass.options.theme.styleIn(link_style, .focus) == null) pass.options.theme.focus else words_of.text_color;
    try pass.out.append(pass.allocator, line);
}

// ─── Faces ───────────────────────────────────────────────────────────────────

/// What `look` makes of the words of `base`.
fn faceOf(pass: *Pass, base: *const Node, look: rich.Look, has_picture: bool) Error!Face {
    const theme = pass.options.theme;
    const scale = pass.scale;
    var face = Face{ .node = base.*, .metrics = undefined, .tall = 0, .foot = 0 };
    const node = &face.node;
    var states: theme_mod.States = .empty;
    if (look.link != 0) {
        face.spot = .{ .entity = base.entity, .row = base.row, .piece = look.link };
        if (pass.options.view) |view| {
            if (view.hover.is(face.spot)) states.insert(.hover);
            if (view.pressed.is(face.spot)) states.insert(.pressed);
        }
        if (pass.isFocusOn(face.spot)) states.insert(.focus);
        node.text_color = theme.accent;
        if (try pass.lookOf(link_style, states)) |style| lay(node, theme, scale, style);
        if (states.contains(.hover) and theme.styleIn(link_style, .hover) == null) node.text_color = look_mod.brighter(node.text_color);
    }
    if (look.style.len != 0) if (try pass.lookOf(look.style, states)) |style| {
        lay(node, theme, scale, style);
        if (style.fill_len != 0 or style.border > 0 or style.image_len != 0) {
            face.box = style;
            face.edge = @round((if (style.padding >= 0) style.padding else box_edge) * scale);
        }
    };
    if (look.color.len != 0) node.text_color = theme.color(look.color, "text");
    if (look.font.len != 0) node.font = look.font;
    if (look.size > 0) node.text_size = @round(look.size * scale);
    if (look.is_bold) node.bold = true;
    if (node.glow > 0 and look.color.len != 0) node.glow_color = node.text_color;
    node.text_size = layout.drawnSize(node.text_size);
    face.metrics = pass.metricsOf(node);
    face.tall = face.metrics.lineHeight(node.text_size);
    face.foot = face.metrics.baseline(node.text_size);
    if (has_picture) {
        const side = @round(face.tall * picture_share);
        // Its middle is the words' middle.
        face.foot += (side - face.tall) / 2;
        face.tall = side;
        face.picture = side;
    }
    return face;
}

/// A style over words that have a look: what it does not say stays.
fn lay(node: *Node, theme: *const theme_mod.Theme, scale: f32, style: *const theme_mod.Style) void {
    if (style.size > 0) node.text_size = @round(style.size * scale);
    if (style.color_len != 0) node.text_color = theme.color(style.getColor(), "text");
    if (style.font_len != 0) node.font = style.getFont();
    if (style.bold) node.bold = true;
    if (style.outline > 0) node.outline = look_mod.strokePixels(style.outline, scale);
    if (style.outline_color_len != 0) node.outline_color = theme.color(style.getOutlineColor(), "background");
    if (style.shadow > 0) node.shadow = look_mod.strokePixels(style.shadow, scale);
    if (style.glow > 0) {
        node.glow = look_mod.glowPixels(style.glow, scale);
        node.glow_strength = look_mod.glowStrength(0, style);
        node.glow_color = if (style.glow_color_len != 0) theme.color(style.getGlowColor(), "accent") else node.text_color;
    }
}

// ─── Rows ────────────────────────────────────────────────────────────────────

fn arrange(pass: *Pass, base: *const Node, source: []const u8, room: f32) Error!Block {
    const line = try rich.read(pass.arena, source, null);
    const faces = try pass.arena.alloc(Face, line.spans.len);
    for (faces, line.spans) |*face, span| face.* = try faceOf(pass, base, span.look, span.icon.len != 0);
    const plain = try faceOf(pass, base, .{}, false);
    const levels: bidi.Levels = if (bidi.isNeeded(line.words)) try bidi.levelsOf(pass.arena, line.words, .by_first_letter) else .{};
    const breaker = Breaker{ .words = line.words, .spans = line.spans, .faces = faces, .joins = levels.of.len != 0 };
    var rows: std.ArrayList(Row) = .empty;
    var block = Block{ .line = line, .faces = faces, .rows = &.{} };
    var start: usize = 0;
    while (start < line.words.len and rows.items.len < text_lines.max_lines) {
        const broken = breaker.rowFrom(start, room);
        const row = try rowOf(pass, &block, start, broken.end, levels, &plain);
        block.wide = @max(block.wide, row.wide);
        block.tall += row.tall;
        try rows.append(pass.arena, row);
        start = broken.next;
    }
    if (rows.items.len == 0) block.tall = plain.tall;
    block.rows = rows.items;
    return block;
}

const Breaker = struct {
    words: []const u8,
    spans: []const rich.Span,
    faces: []const Face,
    joins: bool,

    /// Where the row that begins at `start` ends, and where the next one begins.
    fn rowFrom(self: *const Breaker, start: usize, room: f32) struct { end: usize, next: usize } {
        const text = self.words;
        var span = spanAt(self.spans, start);
        var at = start;
        // Where the stretch it is in begins, and the pen in that.
        var from: f32 = self.faces[span].edge;
        var pen = self.penOf(span);
        var space: ?usize = null;
        while (at < text.len and text[at] != '\n') {
            if (at >= self.spans[span].end) {
                from += pen.x + self.faces[span].edge;
                span += 1;
                from += self.faces[span].edge;
                pen = self.penOf(span);
            }
            const face = &self.faces[span];
            const length = if (face.picture > 0) blk: {
                pen.x += face.picture;
                break :blk rich.picture_mark.len;
            } else if (self.joins) bidi.step(&pen, text, at) else pen.step(text[at..]);
            if (at > start and from + pen.x + face.edge > room) {
                if (space) |found| if (found > start) {
                    at = found;
                };
                break;
            }
            if (text[at] == ' ' or text[at] == '\t') space = at;
            at += length;
        }
        const end = start + std.mem.trimEnd(u8, text[start..at], " \t\r").len;
        var next = at;
        if (next < text.len and text[next] == '\n') {
            next += 1;
        } else {
            while (next < text.len and (text[next] == ' ' or text[next] == '\t')) next += 1;
        }
        return .{ .end = end, .next = next };
    }

    fn penOf(self: *const Breaker, span: usize) font_metrics.Pen {
        const face = &self.faces[span];
        return .{ .metrics = face.metrics, .size = face.node.text_size };
    }
};

fn spanAt(spans: []const rich.Span, index: usize) usize {
    for (spans, 0..) |span, place| if (index < span.end) return place;
    return spans.len - 1;
}

/// The words from `start` to `end` as pieces from left to right.
fn rowOf(pass: *Pass, block: *const Block, start: usize, end: usize, levels: bidi.Levels, plain: *const Face) Error!Row {
    const spans = block.line.spans;
    var pieces: std.ArrayList(Piece) = .empty;
    var row = Row{ .pieces = &.{}, .wide = 0, .tall = plain.tall, .foot = plain.foot };
    if (start < end) {
        row.tall = 0;
        row.foot = 0;
        var at = start;
        var span = spanAt(spans, start);
        while (at < end) {
            while (at >= spans[span].end) span += 1;
            const stop = bidi.sameWay(levels, at, @min(end, spans[span].end));
            const level: u8 = if (levels.of.len == 0) 0 else levels.of[at];
            try pieces.append(pass.arena, .{ .start = @intCast(at), .end = @intCast(stop), .level = level, .span = @intCast(span) });
            at = stop;
        }
    }
    if (levels.of.len != 0) bidi.turnStretches(Piece, pieces.items);
    var below: f32 = 0;
    for (pieces.items) |*piece| {
        const face = &block.faces[piece.span];
        const size = face.node.text_size;
        const own = block.line.words[piece.start..piece.end];
        if (face.picture > 0) {
            piece.wide = face.picture;
        } else if (levels.of.len != 0) {
            const turned = try bidi.stretchOf(pass.arena, block.line.words, .{ .start = piece.start, .end = piece.end }, levels, .{ .metrics = face.metrics, .size = size });
            piece.drawn = turned.drawn;
            piece.wide = turned.width;
        } else {
            piece.drawn = own;
            piece.wide = face.metrics.width(own, size);
        }
        piece.wide += face.edge * 2;
        piece.x = row.wide;
        row.wide += piece.wide;
        row.foot = @max(row.foot, face.foot);
        below = @max(below, face.tall - face.foot);
    }
    if (pieces.items.len != 0) row.tall = row.foot + below;
    row.pieces = pieces.items;
    return row;
}

test {
    _ = @import("rich_layout_tests.zig");
}
