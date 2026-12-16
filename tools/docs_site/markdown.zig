//! **Markdown → HTML, for the docs site** (`site.zig`).
//!
//! A small CommonMark + GitHub-flavoured subset — exactly what `docs/*.md`,
//! `AGENTS.md`, `README.md` and `CHANGELOG.md` use, rendered the way GitHub
//! renders them, so the page a person reads here is the page the agent reads
//! in the repository:
//!
//!   * blocks: ATX headings (with GitHub's heading ids), paragraphs, fenced and
//!     indented code, block quotes, bullet / ordered / task lists (tight and
//!     loose, nested), GFM tables with alignment, thematic breaks, HTML
//!     comments (dropped), link reference definitions;
//!   * inlines: code spans, `*`/`_` emphasis and strong (with CommonMark's
//!     flanking rules, so `snake_case` stays text), `~~strike~~`, inline and
//!     reference links, images, `<https://…>` autolinks, bare `https://` URLs,
//!     backslash escapes, entities, hard breaks, and a short allow-list of
//!     inline HTML (`<br>`, `<kbd>`, `<sub>`, `<sup>`) — any other `<tag>` is
//!     text, escaped.
//!
//! Links go through a `Linker` the caller supplies: it rewrites a written
//! destination (`PACKAGING.md#updates` → `packaging.html#updates`) and names
//! the pages and headings that plain-text mentions (`docs/UI.md → "Theme"`)
//! may be linked to — only when they exist, so an auto-link is never broken.
//! Nothing is fetched and nothing is executed; the output is static HTML.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// A heading as rendered: its level, its text as plain text, and its id.
pub const Heading = struct {
    level: u8,
    text: []const u8,
    id: []const u8,
};

/// How links are resolved. Every returned slice must outlive the render.
pub const Linker = struct {
    context: *anyopaque,
    /// The href to write for a destination as written in the source.
    destination: *const fn (context: *anyopaque, raw: []const u8) []const u8,
    /// The href of the page a path names (`docs/UI.md`, `AGENTS.md`), or null.
    page: *const fn (context: *anyopaque, path: []const u8) ?[]const u8,
    /// The id of the heading whose text is `text` on the page `href`, or null.
    heading: *const fn (context: *anyopaque, href: []const u8, text: []const u8) ?[]const u8,
    /// The `src` to write for an image's destination, when it differs from a
    /// link's (a picture must point at the file's bytes, not a page about it);
    /// null uses `destination`.
    image: ?*const fn (context: *anyopaque, raw: []const u8) []const u8 = null,
};

/// A rendered document.
pub const Result = struct {
    html: []const u8,
    headings: []const Heading,
    /// The first level-1 heading's text, or "".
    title: []const u8,
};

/// Render `source`. Everything is allocated with `arena`.
pub fn render(arena: Allocator, source: []const u8, linker: ?Linker) !Result {
    var out: Writer.Allocating = .init(arena);
    var renderer: Renderer = .{ .arena = arena, .out = &out.writer, .linker = linker };
    const lines = try splitLines(arena, source);
    try renderer.collectReferences(lines);
    try renderer.blocks(lines, false);
    var title: []const u8 = "";
    for (renderer.headings.items) |heading| {
        if (heading.level == 1) {
            title = heading.text;
            break;
        }
    }
    return .{ .html = try out.toOwnedSlice(), .headings = renderer.headings.items, .title = title };
}

/// GitHub's heading id for `text` (github-slugger): lower-case, every
/// punctuation or symbol character dropped (`-` and `_` kept), each space a
/// `-`. `Phase 7 — Direct manipulation` → `phase-7--direct-manipulation`.
pub fn slugify(arena: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte < 0x80) {
            index += 1;
            switch (byte) {
                'A'...'Z' => try out.append(arena, byte + ('a' - 'A')),
                'a'...'z', '0'...'9', '-', '_' => try out.append(arena, byte),
                ' ' => try out.append(arena, '-'),
                else => {},
            }
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch {
            index += 1;
            continue;
        };
        if (index + length > text.len) break;
        const codepoint = std.unicode.utf8Decode(text[index .. index + length]) catch {
            index += length;
            continue;
        };
        if (!isSymbolCodepoint(codepoint)) try out.appendSlice(arena, text[index .. index + length]);
        index += length;
    }
    return out.items;
}

/// Punctuation and symbols GitHub's slugger removes, beyond ASCII: Latin-1's
/// punctuation, the general punctuation block (dashes, quotes, `…`), arrows,
/// mathematical and technical symbols, box drawing, shapes, dingbats, CJK
/// punctuation, full-width punctuation and emoji.
fn isSymbolCodepoint(codepoint: u21) bool {
    return switch (codepoint) {
        0x80...0xBF, 0xD7, 0xF7 => true,
        0x2000...0x2BFF => true,
        0x3000...0x303F => true,
        0xFE00...0xFE0F, 0xFE30...0xFE4F => true,
        0xFF00...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => true,
        0x1F000...0x1FAFF => true,
        else => false,
    };
}

fn splitLines(arena: Allocator, source: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, source, '\n');
    while (split.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.indexOfScalar(u8, line, '\t') == null) {
            try lines.append(arena, line);
            continue;
        }
        // A tab is four columns (CommonMark's tab stop), wherever it is.
        var expanded: std.ArrayList(u8) = .empty;
        for (line) |byte| {
            if (byte == '\t') {
                const pad = 4 - (expanded.items.len % 4);
                try expanded.appendNTimes(arena, ' ', pad);
            } else try expanded.append(arena, byte);
        }
        try lines.append(arena, expanded.items);
    }
    return lines.items;
}

// ─── Line classification ─────────────────────────────────────────────────────

fn leadingSpaces(line: []const u8) usize {
    var count: usize = 0;
    while (count < line.len and line[count] == ' ') count += 1;
    return count;
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " ").len == 0;
}

const Fence = struct {
    indent: usize,
    char: u8,
    length: usize,
    info: []const u8,
};

fn fenceStart(line: []const u8) ?Fence {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    const char = line[indent];
    if (char != '`' and char != '~') return null;
    var end = indent;
    while (end < line.len and line[end] == char) end += 1;
    const length = end - indent;
    if (length < 3) return null;
    const info = std.mem.trim(u8, line[end..], " ");
    if (char == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
    return .{ .indent = indent, .char = char, .length = length, .info = info };
}

fn closesFence(line: []const u8, fence: Fence) bool {
    const indent = leadingSpaces(line);
    if (indent > 3) return false;
    var end = indent;
    while (end < line.len and line[end] == fence.char) end += 1;
    if (end - indent < fence.length) return false;
    return isBlank(line[end..]);
}

const Atx = struct {
    level: u8,
    text: []const u8,
};

fn atxHeading(line: []const u8) ?Atx {
    const indent = leadingSpaces(line);
    if (indent > 3) return null;
    var end = indent;
    while (end < line.len and line[end] == '#') end += 1;
    const level = end - indent;
    if (level == 0 or level > 6) return null;
    if (end < line.len and line[end] != ' ') return null;
    var text = std.mem.trim(u8, line[end..], " ");
    // An optional closing sequence of `#`s, preceded by a space.
    var close = text.len;
    while (close > 0 and text[close - 1] == '#') close -= 1;
    if (close < text.len and (close == 0 or text[close - 1] == ' ')) text = std.mem.trimEnd(u8, text[0..close], " ");
    return .{ .level = @intCast(level), .text = text };
}

fn isThematicBreak(line: []const u8) bool {
    const indent = leadingSpaces(line);
    if (indent > 3) return false;
    const rest = line[indent..];
    if (rest.len == 0) return false;
    const char = rest[0];
    if (char != '-' and char != '*' and char != '_') return false;
    var count: usize = 0;
    for (rest) |byte| {
        if (byte == char) {
            count += 1;
        } else if (byte != ' ') return false;
    }
    return count >= 3;
}

const Marker = struct {
    indent: usize,
    ordered: bool,
    /// `-`, `*`, `+` for a bullet; `.` or `)` for an ordered item.
    char: u8,
    number: u32,
    /// Column where the item's content starts.
    content_column: usize,
    /// True when nothing follows the marker on its line.
    empty: bool,
};

fn listMarker(line: []const u8) ?Marker {
    const indent = leadingSpaces(line);
    if (indent > 3 or indent >= line.len) return null;
    var cursor = indent;
    var marker: Marker = .{ .indent = indent, .ordered = false, .char = 0, .number = 0, .content_column = 0, .empty = false };
    const first = line[cursor];
    if (first == '-' or first == '*' or first == '+') {
        marker.char = first;
        cursor += 1;
    } else if (std.ascii.isDigit(first)) {
        var end = cursor;
        while (end < line.len and std.ascii.isDigit(line[end]) and end - cursor < 9) end += 1;
        if (end >= line.len or (line[end] != '.' and line[end] != ')')) return null;
        marker.ordered = true;
        marker.number = std.fmt.parseInt(u32, line[cursor..end], 10) catch return null;
        marker.char = line[end];
        cursor = end + 1;
    } else return null;
    if (cursor < line.len and line[cursor] != ' ') return null;
    if (cursor >= line.len or isBlank(line[cursor..])) {
        marker.empty = true;
        marker.content_column = cursor + 1;
        return marker;
    }
    var spaces: usize = 0;
    while (cursor + spaces < line.len and line[cursor + spaces] == ' ') spaces += 1;
    marker.content_column = if (spaces > 4) cursor + 1 else cursor + spaces;
    return marker;
}

fn isBlockquoteStart(line: []const u8) bool {
    const indent = leadingSpaces(line);
    return indent <= 3 and indent < line.len and line[indent] == '>';
}

fn startsComment(line: []const u8) bool {
    const indent = leadingSpaces(line);
    return indent <= 3 and std.mem.startsWith(u8, line[indent..], "<!--");
}

fn isTableDelimiter(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " ");
    if (trimmed.len == 0) return false;
    var dashes = false;
    var cells: usize = 0;
    var cell_has_dash = false;
    for (trimmed, 0..) |byte, index| {
        switch (byte) {
            '-' => {
                dashes = true;
                cell_has_dash = true;
            },
            ':', ' ' => {},
            '|' => {
                if (index != 0) {
                    if (!cell_has_dash) return false;
                    cells += 1;
                }
                cell_has_dash = false;
            },
            else => return false,
        }
    }
    if (cell_has_dash) cells += 1;
    return dashes and cells >= 1 and (std.mem.indexOfScalar(u8, trimmed, '|') != null or cells >= 1);
}

fn startsTable(lines: []const []const u8, index: usize) bool {
    if (index + 1 >= lines.len) return false;
    if (std.mem.indexOfScalar(u8, lines[index], '|') == null) return false;
    if (!isTableDelimiter(lines[index + 1])) return false;
    return splitCells(lines[index]).count() == splitCells(lines[index + 1]).count();
}

/// Can this line start a block that interrupts a paragraph?
fn interruptsParagraph(line: []const u8) bool {
    if (fenceStart(line) != null) return true;
    if (atxHeading(line) != null) return true;
    if (isBlockquoteStart(line)) return true;
    if (isThematicBreak(line)) return true;
    if (startsComment(line)) return true;
    if (listMarker(line)) |marker| {
        if (marker.empty) return false;
        if (marker.ordered and marker.number != 1) return false;
        return true;
    }
    return false;
}

// ─── Table cells ─────────────────────────────────────────────────────────────

const CellIterator = struct {
    text: []const u8,
    index: usize = 0,
    done: bool = false,

    fn next(self: *CellIterator) ?[]const u8 {
        if (self.done) return null;
        var cursor = self.index;
        while (cursor < self.text.len) : (cursor += 1) {
            if (self.text[cursor] == '\\' and cursor + 1 < self.text.len) {
                cursor += 1;
                continue;
            }
            if (self.text[cursor] == '|') break;
        }
        const cell = std.mem.trim(u8, self.text[self.index..cursor], " ");
        if (cursor >= self.text.len) {
            self.done = true;
        } else self.index = cursor + 1;
        return cell;
    }

    fn count(self: CellIterator) usize {
        var copy = self;
        var total: usize = 0;
        while (copy.next()) |_| total += 1;
        return total;
    }
};

fn splitCells(line: []const u8) CellIterator {
    var text = std.mem.trim(u8, line, " ");
    if (text.len > 0 and text[0] == '|') text = text[1..];
    if (text.len > 0 and text[text.len - 1] == '|' and !(text.len >= 2 and text[text.len - 2] == '\\')) text = text[0 .. text.len - 1];
    return .{ .text = text };
}

const Align = enum { none, left, center, right };

// ─── The renderer ────────────────────────────────────────────────────────────

const Renderer = struct {
    arena: Allocator,
    out: *Writer,
    linker: ?Linker,
    headings: std.ArrayList(Heading) = .empty,
    slug_counts: std.StringHashMapUnmanaged(u32) = .empty,
    /// Link reference definitions: normalised label → destination.
    references: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn write(self: *Renderer, text: []const u8) !void {
        try self.out.writeAll(text);
    }

    fn print(self: *Renderer, comptime format: []const u8, args: anytype) !void {
        try self.out.print(format, args);
    }

    /// Take every `[label]: destination` line (outside code) out of the
    /// document and remember it; the line becomes blank.
    fn collectReferences(self: *Renderer, lines: [][]const u8) !void {
        var fence: ?Fence = null;
        for (lines) |*line| {
            if (fence) |open| {
                if (closesFence(line.*, open)) fence = null;
                continue;
            }
            if (fenceStart(line.*)) |started| {
                fence = started;
                continue;
            }
            const indent = leadingSpaces(line.*);
            if (indent > 3) continue;
            const rest = line.*[indent..];
            if (rest.len < 4 or rest[0] != '[') continue;
            const close = std.mem.indexOf(u8, rest, "]:") orelse continue;
            if (close < 2) continue;
            const label = rest[1..close];
            if (std.mem.indexOfAny(u8, label, "[]") != null) continue;
            var destination = std.mem.trim(u8, rest[close + 2 ..], " ");
            if (destination.len == 0) continue;
            if (std.mem.indexOfScalar(u8, destination, ' ')) |space| destination = destination[0..space];
            if (destination.len >= 2 and destination[0] == '<' and destination[destination.len - 1] == '>') destination = destination[1 .. destination.len - 1];
            const key = try normaliseLabel(self.arena, label);
            if (!self.references.contains(key)) try self.references.put(self.arena, key, destination);
            line.* = "";
        }
    }

    /// Render a run of block-level lines. `tight` is a tight list item's
    /// content: its paragraphs lose their `<p>`.
    fn blocks(self: *Renderer, lines: []const []const u8, tight: bool) anyerror!void {
        var index: usize = 0;
        var first_block = true;
        while (index < lines.len) {
            const line = lines[index];
            if (isBlank(line)) {
                index += 1;
                continue;
            }
            if (!first_block and tight) try self.write("\n");
            first_block = false;
            if (fenceStart(line)) |fence| {
                index = try self.fencedCode(lines, index, fence);
                continue;
            }
            if (atxHeading(line)) |atx| {
                try self.heading(atx);
                index += 1;
                continue;
            }
            if (isThematicBreak(line)) {
                try self.write("<hr>\n");
                index += 1;
                continue;
            }
            if (startsComment(line)) {
                while (index < lines.len and std.mem.indexOf(u8, lines[index], "-->") == null) index += 1;
                index += 1;
                continue;
            }
            if (isBlockquoteStart(line)) {
                index = try self.blockquote(lines, index);
                continue;
            }
            if (listMarker(line) != null) {
                index = try self.list(lines, index);
                continue;
            }
            if (leadingSpaces(line) >= 4) {
                index = try self.indentedCode(lines, index);
                continue;
            }
            if (startsTable(lines, index)) {
                index = try self.table(lines, index);
                continue;
            }
            index = try self.paragraph(lines, index, tight);
        }
    }

    fn fencedCode(self: *Renderer, lines: []const []const u8, start: usize, fence: Fence) !usize {
        var index = start + 1;
        const language = if (std.mem.indexOfScalar(u8, fence.info, ' ')) |space| fence.info[0..space] else fence.info;
        if (language.len > 0) {
            try self.write("<pre><code class=\"language-");
            try self.escaped(language);
            try self.write("\">");
        } else try self.write("<pre><code>");
        while (index < lines.len) : (index += 1) {
            const line = lines[index];
            if (closesFence(line, fence)) {
                index += 1;
                break;
            }
            const strip = @min(leadingSpaces(line), fence.indent);
            try self.escaped(line[strip..]);
            try self.write("\n");
        }
        try self.write("</code></pre>\n");
        return index;
    }

    fn indentedCode(self: *Renderer, lines: []const []const u8, start: usize) !usize {
        var end = start;
        var last_content = start;
        while (end < lines.len) : (end += 1) {
            if (isBlank(lines[end])) continue;
            if (leadingSpaces(lines[end]) < 4) break;
            last_content = end;
        }
        try self.write("<pre><code>");
        for (lines[start .. last_content + 1]) |line| {
            try self.escaped(if (line.len >= 4) line[4..] else "");
            try self.write("\n");
        }
        try self.write("</code></pre>\n");
        return last_content + 1;
    }

    fn heading(self: *Renderer, atx: Atx) !void {
        const text = try self.plain(atx.text);
        const base = try slugify(self.arena, text);
        const seen = self.slug_counts.get(base) orelse 0;
        try self.slug_counts.put(self.arena, base, seen + 1);
        const id = if (seen == 0) base else try std.fmt.allocPrint(self.arena, "{s}-{d}", .{ base, seen });
        try self.headings.append(self.arena, .{ .level = atx.level, .text = text, .id = id });
        try self.print("<h{d} id=\"", .{atx.level});
        try self.escaped(id);
        try self.write("\"><a class=\"anchor\" href=\"#");
        try self.escaped(id);
        try self.write("\" aria-hidden=\"true\">#</a>");
        try self.inlines(atx.text, .{});
        try self.print("</h{d}>\n", .{atx.level});
    }

    fn blockquote(self: *Renderer, lines: []const []const u8, start: usize) !usize {
        var inner: std.ArrayList([]const u8) = .empty;
        var index = start;
        var in_paragraph = false;
        while (index < lines.len) : (index += 1) {
            const line = lines[index];
            if (isBlockquoteStart(line)) {
                var rest = line[leadingSpaces(line) + 1 ..];
                if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
                try inner.append(self.arena, rest);
                in_paragraph = !isBlank(rest) and fenceStart(rest) == null;
                continue;
            }
            // A lazy continuation line of a paragraph inside the quote.
            if (in_paragraph and !isBlank(line) and !interruptsParagraph(line)) {
                try inner.append(self.arena, line);
                continue;
            }
            break;
        }
        try self.write("<blockquote>\n");
        try self.blocks(inner.items, false);
        try self.write("</blockquote>\n");
        return index;
    }

    fn list(self: *Renderer, lines: []const []const u8, start: usize) !usize {
        const first = listMarker(lines[start]).?;
        var items: std.ArrayList([]const []const u8) = .empty;
        var loose = false;
        var index = start;
        while (index < lines.len) {
            const marker = listMarker(lines[index]) orelse break;
            if (marker.ordered != first.ordered or marker.char != first.char) break;
            if (isThematicBreak(lines[index])) break;
            var item: std.ArrayList([]const u8) = .empty;
            const opening = lines[index];
            try item.append(self.arena, if (marker.empty) "" else opening[@min(marker.content_column, opening.len)..]);
            index += 1;
            var gap_inside = false;
            while (index < lines.len) {
                const line = lines[index];
                if (isBlank(line)) {
                    var next = index;
                    while (next < lines.len and isBlank(lines[next])) next += 1;
                    if (next < lines.len and leadingSpaces(lines[next]) >= marker.content_column) {
                        while (index < next) : (index += 1) try item.append(self.arena, "");
                        gap_inside = true;
                        continue;
                    }
                    break;
                }
                if (leadingSpaces(line) >= marker.content_column) {
                    try item.append(self.arena, line[marker.content_column..]);
                    index += 1;
                    continue;
                }
                const previous = item.items[item.items.len - 1];
                if (!isBlank(previous) and !interruptsParagraph(line) and listMarker(line) == null and !startsTable(lines, index)) {
                    try item.append(self.arena, std.mem.trimStart(u8, line, " "));
                    index += 1;
                    continue;
                }
                break;
            }
            if (gap_inside and itemHasGapBetweenBlocks(item.items)) loose = true;
            try items.append(self.arena, item.items);
            // Blank lines between two items make the list loose.
            var next = index;
            while (next < lines.len and isBlank(lines[next])) next += 1;
            if (next > index and next < lines.len) {
                if (listMarker(lines[next])) |following| {
                    if (following.ordered == first.ordered and following.char == first.char and !isThematicBreak(lines[next])) {
                        loose = true;
                        index = next;
                        continue;
                    }
                }
            }
            if (next > index) break;
        }

        if (first.ordered) {
            if (first.number != 1) try self.print("<ol start=\"{d}\">\n", .{first.number}) else try self.write("<ol>\n");
        } else try self.write("<ul>\n");
        for (items.items) |item| {
            var content = item;
            var task: ?u8 = null;
            if (content.len > 0) {
                const head = content[0];
                if (head.len >= 3 and head[0] == '[' and head[2] == ']' and (head.len == 3 or head[3] == ' ')) {
                    switch (head[1]) {
                        ' ', 'x', 'X', '~' => {
                            task = head[1];
                            const rest = if (head.len > 4) head[4..] else "";
                            const copy = try self.arena.dupe([]const u8, content);
                            copy[0] = rest;
                            content = copy;
                        },
                        else => {},
                    }
                }
            }
            if (task) |state| {
                try self.write("<li class=\"task\">");
                switch (state) {
                    'x', 'X' => try self.write("<input type=\"checkbox\" disabled checked> "),
                    '~' => try self.write("<span class=\"task-wip\" title=\"in progress\">~</span> "),
                    else => try self.write("<input type=\"checkbox\" disabled> "),
                }
            } else try self.write("<li>");
            if (!loose) {
                try self.blocks(content, true);
            } else {
                try self.write("\n");
                try self.blocks(content, false);
            }
            try self.write("</li>\n");
        }
        try self.write(if (first.ordered) "</ol>\n" else "</ul>\n");
        return index;
    }

    fn table(self: *Renderer, lines: []const []const u8, start: usize) !usize {
        var aligns: std.ArrayList(Align) = .empty;
        var delimiter = splitCells(lines[start + 1]);
        while (delimiter.next()) |cell| {
            const left = cell.len > 0 and cell[0] == ':';
            const right = cell.len > 0 and cell[cell.len - 1] == ':';
            try aligns.append(self.arena, if (left and right) .center else if (right) .right else if (left) .left else .none);
        }
        try self.write("<div class=\"table-wrap\"><table>\n<thead>\n");
        try self.tableRow(lines[start], aligns.items, "th");
        try self.write("</thead>\n");
        var index = start + 2;
        var body = false;
        while (index < lines.len) : (index += 1) {
            const line = lines[index];
            if (isBlank(line) or std.mem.indexOfScalar(u8, line, '|') == null) break;
            if (interruptsParagraph(line)) break;
            if (!body) {
                try self.write("<tbody>\n");
                body = true;
            }
            try self.tableRow(line, aligns.items, "td");
        }
        if (body) try self.write("</tbody>\n");
        try self.write("</table></div>\n");
        return index;
    }

    fn tableRow(self: *Renderer, line: []const u8, aligns: []const Align, tag: []const u8) !void {
        try self.write("<tr>");
        var cells = splitCells(line);
        for (aligns) |alignment| {
            const cell = cells.next() orelse "";
            try self.print("<{s}", .{tag});
            switch (alignment) {
                .none => {},
                .left => try self.write(" style=\"text-align:left\""),
                .center => try self.write(" style=\"text-align:center\""),
                .right => try self.write(" style=\"text-align:right\""),
            }
            try self.write(">");
            try self.inlines(try unescapePipes(self.arena, cell), .{});
            try self.print("</{s}>", .{tag});
        }
        try self.write("</tr>\n");
    }

    fn paragraph(self: *Renderer, lines: []const []const u8, start: usize, tight: bool) !usize {
        var text: std.ArrayList(u8) = .empty;
        var index = start;
        while (index < lines.len) : (index += 1) {
            const line = lines[index];
            if (isBlank(line)) break;
            if (index > start and (interruptsParagraph(line) or startsTable(lines, index))) break;
            if (index > start) try text.append(self.arena, '\n');
            const content = std.mem.trimStart(u8, line, " ");
            const trimmed = std.mem.trimEnd(u8, content, " ");
            try text.appendSlice(self.arena, trimmed);
            // Two trailing spaces: a hard break (marked for `inlines`).
            if (content.len - trimmed.len >= 2) try text.append(self.arena, hard_break);
        }
        while (text.items.len > 0 and text.items[text.items.len - 1] == hard_break) _ = text.pop();
        if (!tight) try self.write("<p>");
        try self.inlines(text.items, .{});
        if (!tight) try self.write("</p>\n");
        return index;
    }

    // ─── Inlines ─────────────────────────────────────────────────────────

    const InlineMode = struct {
        /// Plain text only (heading ids and titles): no tags, no escaping.
        text: bool = false,
        /// Inside a link: no nested links or auto-links.
        in_link: bool = false,
    };

    /// `source` as plain text, the way a browser's textContent would read it.
    fn plain(self: *Renderer, source: []const u8) ![]const u8 {
        var buffer: Writer.Allocating = .init(self.arena);
        const saved = self.out;
        self.out = &buffer.writer;
        defer self.out = saved;
        try self.inlines(source, .{ .text = true });
        return buffer.toOwnedSlice();
    }

    fn escaped(self: *Renderer, text: []const u8) !void {
        try writeEscaped(self.out, text);
    }

    fn textRun(self: *Renderer, text: []const u8, mode: InlineMode) !void {
        if (mode.text) return self.write(text);
        try self.escaped(text);
    }

    fn inlines(self: *Renderer, text: []const u8, mode: InlineMode) anyerror!void {
        var index: usize = 0;
        // Start of the plain text not written yet. It is written BEFORE a
        // helper runs: a helper that matches writes its construct at once, and
        // one that does not writes nothing, so the order always holds.
        var pending: usize = 0;
        while (index < text.len) {
            const byte = text[index];
            const special = switch (byte) {
                '\\', '`', '*', '_', '~', '[', '!', '<', '&', hard_break => true,
                'h', 'd', 'A', 'C', 'R' => !mode.in_link and !mode.text,
                else => false,
            };
            if (!special) {
                index += 1;
                continue;
            }
            try self.textRun(text[pending..index], mode);
            pending = index;
            const consumed: ?usize = switch (byte) {
                '\\' => try self.escape(text, index, mode),
                '`' => try self.codeSpan(text, index, mode),
                '*', '_', '~' => try self.emphasis(text, index, mode),
                '[' => try self.link(text, index, mode, false),
                '!' => if (index + 1 < text.len and text[index + 1] == '[') try self.link(text, index + 1, mode, true) else null,
                '<' => try self.angle(text, index, mode),
                '&' => try self.entity(text, index, mode),
                hard_break => blk: {
                    if (!mode.text) try self.write("<br>");
                    break :blk 1;
                },
                'h' => try self.bareUrl(text, index),
                else => try self.pathMention(text, index),
            };
            if (consumed) |length| {
                index += length;
                pending = index;
                continue;
            }
            // Not a construct: an emphasis run is literal as a WHOLE run (so
            // the next delimiter of it is not tried as an opener on its own).
            index += if (byte == '*' or byte == '_' or byte == '~') runLength(text, index, byte) else 1;
        }
        try self.textRun(text[pending..], mode);
    }

    // Every inline helper returns the number of bytes it consumed and has
    // ALREADY written its output, or null having written nothing.
    fn escape(self: *Renderer, text: []const u8, index: usize, mode: InlineMode) !?usize {
        if (index + 1 >= text.len) return null;
        const next = text[index + 1];
        if (next == '\n') {
            if (!mode.text) try self.write("<br>\n");
            return 2;
        }
        if (!isAsciiPunctuation(next)) return null;
        try self.textRun(text[index + 1 .. index + 2], mode);
        return 2;
    }

    fn codeSpan(self: *Renderer, text: []const u8, index: usize, mode: InlineMode) !?usize {
        const run = runLength(text, index, '`');
        var search = index + run;
        while (search < text.len) {
            const at = std.mem.indexOfScalarPos(u8, text, search, '`') orelse return null;
            const length = runLength(text, at, '`');
            if (length == run) {
                var content = try self.arena.dupe(u8, text[index + run .. at]);
                for (content) |*byte| {
                    if (byte.* == '\n' or byte.* == hard_break) byte.* = ' ';
                }
                if (content.len >= 2 and content[0] == ' ' and content[content.len - 1] == ' ' and !isBlank(content)) content = content[1 .. content.len - 1];
                if (mode.text) {
                    try self.write(content);
                    return at + run - index;
                }
                const page = if (!mode.in_link) self.pageFor(content) else null;
                if (page) |href| {
                    try self.write("<a href=\"");
                    try self.escaped(href);
                    try self.write("\">");
                }
                try self.write("<code>");
                try self.escaped(content);
                try self.write("</code>");
                if (page != null) try self.write("</a>");
                return at + run - index;
            }
            search = at + length;
        }
        return null;
    }

    fn emphasis(self: *Renderer, text: []const u8, index: usize, mode: InlineMode) !?usize {
        const char = text[index];
        const run = runLength(text, index, char);
        if (char == '~') {
            if (run != 2) return null;
            if (!canOpen(text, index, run, char)) return null;
            const close = findCloser(text, index + run, char, 2) orelse return null;
            if (!mode.text) try self.write("<del>");
            try self.inlines(text[index + 2 .. close], mode);
            if (!mode.text) try self.write("</del>");
            return close + 2 - index;
        }
        if (!canOpen(text, index, run, char)) return null;
        // `***x***`, then `**x**`, then `*x*`.
        var width: usize = @min(run, 3);
        while (width > 0) : (width -= 1) {
            const close = findCloser(text, index + run, char, width) orelse continue;
            if (close <= index + run) continue; // nothing inside
            const open_tags: []const u8 = switch (width) {
                1 => "<em>",
                2 => "<strong>",
                else => "<em><strong>",
            };
            const close_tags: []const u8 = switch (width) {
                1 => "</em>",
                2 => "</strong>",
                else => "</strong></em>",
            };
            // Extra delimiters before the opener are literal text.
            if (run > width) try self.textRun(text[index .. index + run - width], mode);
            if (!mode.text) try self.write(open_tags);
            try self.inlines(text[index + run .. close], mode);
            if (!mode.text) try self.write(close_tags);
            return close + width - index;
        }
        return null;
    }

    fn link(self: *Renderer, text: []const u8, bracket: usize, mode: InlineMode, image: bool) !?usize {
        const start = if (image) bracket - 1 else bracket;
        const close = matchingBracket(text, bracket) orelse return null;
        const label = text[bracket + 1 .. close];
        var destination: []const u8 = undefined;
        var end: usize = undefined;
        if (close + 1 < text.len and text[close + 1] == '(') {
            const parsed = parseInlineDestination(text, close + 1) orelse return null;
            destination = parsed.destination;
            end = parsed.end;
        } else if (close + 1 < text.len and text[close + 1] == '[') {
            const second = matchingBracket(text, close + 1) orelse return null;
            const reference = if (second == close + 2) label else text[close + 2 .. second];
            destination = self.references.get(try normaliseLabel(self.arena, reference)) orelse return null;
            end = second + 1;
        } else {
            destination = self.references.get(try normaliseLabel(self.arena, label)) orelse return null;
            end = close + 1;
        }
        if (mode.in_link and !image) return null;
        if (mode.text) {
            try self.inlines(label, mode);
            return end - start;
        }
        const unescaped = try unescapeDestination(self.arena, destination);
        const href = if (image) self.resolveImage(unescaped) else self.resolve(unescaped);
        if (image) {
            try self.write("<img src=\"");
            try self.escaped(href);
            try self.write("\" alt=\"");
            try self.escaped(try self.plain(label));
            try self.write("\">");
        } else {
            try self.write("<a href=\"");
            try self.escaped(href);
            try self.write("\">");
            try self.inlines(label, .{ .in_link = true });
            try self.write("</a>");
        }
        return end - start;
    }

    fn angle(self: *Renderer, text: []const u8, index: usize, mode: InlineMode) !?usize {
        const rest = text[index..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.indexOf(u8, rest, "-->") orelse return null;
            return end + 3;
        }
        const close = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
        const inner = rest[1..close];
        if (std.mem.startsWith(u8, inner, "https://") or std.mem.startsWith(u8, inner, "http://") or std.mem.startsWith(u8, inner, "mailto:")) {
            if (std.mem.indexOfAny(u8, inner, " \n<") != null) return null;
            if (mode.text) {
                try self.write(inner);
            } else if (mode.in_link) {
                try self.escaped(inner);
            } else {
                try self.write("<a href=\"");
                try self.escaped(inner);
                try self.write("\">");
                try self.escaped(inner);
                try self.write("</a>");
            }
            return close + 1;
        }
        for (allowed_tags) |tag| {
            if (std.ascii.eqlIgnoreCase(inner, tag)) {
                if (!mode.text) {
                    try self.write("<");
                    try self.write(tag);
                    try self.write(">");
                }
                return close + 1;
            }
        }
        return null;
    }

    fn entity(self: *Renderer, text: []const u8, index: usize, mode: InlineMode) !?usize {
        var end = index + 1;
        if (end < text.len and text[end] == '#') end += 1;
        const name_start = end;
        while (end < text.len and end - name_start < 32 and std.ascii.isAlphanumeric(text[end])) end += 1;
        if (end == name_start or end >= text.len or text[end] != ';') return null;
        // A character reference passes through as written, in both modes.
        _ = mode;
        try self.write(text[index .. end + 1]);
        return end + 1 - index;
    }

    fn bareUrl(self: *Renderer, text: []const u8, index: usize) !?usize {
        if (index > 0 and !isBoundaryBefore(text[index - 1])) return null;
        const rest = text[index..];
        if (!std.mem.startsWith(u8, rest, "https://") and !std.mem.startsWith(u8, rest, "http://")) return null;
        var end: usize = 0;
        while (end < rest.len and !std.ascii.isWhitespace(rest[end]) and rest[end] != '<' and rest[end] != hard_break and rest[end] != '`') end += 1;
        // Trailing punctuation belongs to the sentence, and so does a `)`
        // that closes nothing inside the URL.
        while (end > 0) {
            const last = rest[end - 1];
            if (std.mem.indexOfScalar(u8, ".,:;!?'\"*_", last) != null) {
                end -= 1;
                continue;
            }
            if (last == ')' and std.mem.count(u8, rest[0..end], "(") < std.mem.count(u8, rest[0..end], ")")) {
                end -= 1;
                continue;
            }
            break;
        }
        const url = rest[0..end];
        if (url.len <= "https://".len) return null;
        try self.write("<a href=\"");
        try self.escaped(url);
        try self.write("\">");
        try self.escaped(url);
        try self.write("</a>");
        return end;
    }

    /// `docs/UI.md`, `AGENTS.md`, and `docs/UI.md → "Theme"` written as plain
    /// text become links — only to a page (and a heading) that exists.
    fn pathMention(self: *Renderer, text: []const u8, index: usize) !?usize {
        if (index > 0 and !isBoundaryBefore(text[index - 1])) return null;
        const rest = text[index..];
        var end: usize = 0;
        if (std.mem.startsWith(u8, rest, "docs/")) {
            end = "docs/".len;
            while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_' or rest[end] == '-')) end += 1;
            if (!std.mem.startsWith(u8, rest[end..], ".md")) return null;
            end += 3;
        } else {
            for ([_][]const u8{ "AGENTS.md", "CHANGELOG.md", "README.md" }) |name| {
                if (std.mem.startsWith(u8, rest, name)) end = name.len;
            }
            if (end == 0) return null;
        }
        if (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '/')) return null;
        const href = self.pageFor(rest[0..end]) orelse return null;
        // A section named after it: ` → "Heading"` or ` -> "Heading"`.
        var phrase_end = end;
        var target = href;
        for ([_][]const u8{ " \u{2192} \"", " -> \"" }) |arrow| {
            if (!std.mem.startsWith(u8, rest[end..], arrow)) continue;
            const quote_start = end + arrow.len;
            const quote_end = std.mem.indexOfScalarPos(u8, rest, quote_start, '"') orelse break;
            const name = rest[quote_start..quote_end];
            if (std.mem.indexOfScalar(u8, name, '\n') != null) break;
            if (self.linker) |linker| {
                if (linker.heading(linker.context, href, name)) |id| {
                    target = try std.fmt.allocPrint(self.arena, "{s}#{s}", .{ href, id });
                    phrase_end = quote_end + 1;
                }
            }
            break;
        }
        try self.write("<a href=\"");
        try self.escaped(target);
        try self.write("\">");
        try self.escaped(rest[0..phrase_end]);
        try self.write("</a>");
        return phrase_end;
    }

    fn pageFor(self: *Renderer, path: []const u8) ?[]const u8 {
        const linker = self.linker orelse return null;
        return linker.page(linker.context, path);
    }

    fn resolve(self: *Renderer, destination: []const u8) []const u8 {
        const linker = self.linker orelse return destination;
        return linker.destination(linker.context, destination);
    }

    fn resolveImage(self: *Renderer, destination: []const u8) []const u8 {
        const linker = self.linker orelse return destination;
        const image = linker.image orelse return linker.destination(linker.context, destination);
        return image(linker.context, destination);
    }
};

/// Inline HTML that passes through; any other tag is escaped text.
const allowed_tags = [_][]const u8{ "br", "br/", "br /", "kbd", "/kbd", "sub", "/sub", "sup", "/sup" };

/// Marks a hard line break inside a paragraph's joined text (two trailing
/// spaces in the source). A control byte no Markdown file contains.
const hard_break: u8 = 0x01;

fn runLength(text: []const u8, index: usize, char: u8) usize {
    var end = index;
    while (end < text.len and text[end] == char) end += 1;
    return end - index;
}

fn isAsciiPunctuation(byte: u8) bool {
    return switch (byte) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

fn isWhitespaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\n' or byte == '\t' or byte == hard_break;
}

fn isBoundaryBefore(byte: u8) bool {
    return isWhitespaceByte(byte) or byte == '(' or byte == '[' or byte == '"' or byte == '\'';
}

fn flanking(text: []const u8, start: usize, end: usize) struct { left: bool, right: bool, before_punct: bool, after_punct: bool } {
    const before: u8 = if (start > 0) text[start - 1] else ' ';
    const after: u8 = if (end < text.len) text[end] else ' ';
    const before_space = isWhitespaceByte(before);
    const after_space = isWhitespaceByte(after);
    const before_punct = isAsciiPunctuation(before);
    const after_punct = isAsciiPunctuation(after);
    return .{
        .left = !after_space and (!after_punct or before_space or before_punct),
        .right = !before_space and (!before_punct or after_space or after_punct),
        .before_punct = before_punct,
        .after_punct = after_punct,
    };
}

fn canOpen(text: []const u8, index: usize, run: usize, char: u8) bool {
    const sides = flanking(text, index, index + run);
    if (char == '_') return sides.left and (!sides.right or sides.before_punct);
    return sides.left;
}

fn canClose(text: []const u8, index: usize, run: usize, char: u8) bool {
    const sides = flanking(text, index, index + run);
    if (char == '_') return sides.right and (!sides.left or sides.after_punct);
    return sides.right;
}

/// The start of the first run of `char` at or after `from` that can close a
/// span `width` wide, skipping code spans, escapes and link destinations.
fn findCloser(text: []const u8, from: usize, char: u8, width: usize) ?usize {
    var index = from;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '\\') {
            index += 2;
            continue;
        }
        if (byte == '`') {
            const run = runLength(text, index, '`');
            var search = index + run;
            var closed: ?usize = null;
            while (search < text.len) {
                const at = std.mem.indexOfScalarPos(u8, text, search, '`') orelse break;
                const length = runLength(text, at, '`');
                if (length == run) {
                    closed = at + length;
                    break;
                }
                search = at + length;
            }
            index = closed orelse index + run;
            continue;
        }
        if (byte == char) {
            const run = runLength(text, index, char);
            if (run >= width and canClose(text, index, run, char)) {
                // Close with the run's LAST `width` delimiters.
                return index + run - width;
            }
            index += run;
            continue;
        }
        index += 1;
    }
    return null;
}

fn matchingBracket(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var index = open;
    while (index < text.len) : (index += 1) {
        switch (text[index]) {
            '\\' => index += 1,
            '`' => {
                const run = runLength(text, index, '`');
                var search = index + run;
                while (search < text.len) {
                    const at = std.mem.indexOfScalarPos(u8, text, search, '`') orelse break;
                    const length = runLength(text, at, '`');
                    if (length == run) {
                        index = at + length - 1;
                        break;
                    }
                    search = at + length;
                } else {}
            },
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return index;
            },
            else => {},
        }
    }
    return null;
}

const InlineDestination = struct {
    destination: []const u8,
    /// One past the closing `)`.
    end: usize,
};

/// `(destination "title")` starting at the `(`.
fn parseInlineDestination(text: []const u8, open: usize) ?InlineDestination {
    var index = open + 1;
    while (index < text.len and isWhitespaceByte(text[index])) index += 1;
    var destination: []const u8 = "";
    if (index < text.len and text[index] == '<') {
        const close = std.mem.indexOfScalarPos(u8, text, index, '>') orelse return null;
        destination = text[index + 1 .. close];
        index = close + 1;
    } else {
        const start = index;
        var depth: usize = 0;
        while (index < text.len) : (index += 1) {
            const byte = text[index];
            if (byte == '\\' and index + 1 < text.len) {
                index += 1;
                continue;
            }
            if (isWhitespaceByte(byte)) break;
            if (byte == '(') depth += 1;
            if (byte == ')') {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        destination = text[start..index];
    }
    while (index < text.len and isWhitespaceByte(text[index])) index += 1;
    if (index < text.len and (text[index] == '"' or text[index] == '\'')) {
        const quote = text[index];
        const close = std.mem.indexOfScalarPos(u8, text, index + 1, quote) orelse return null;
        index = close + 1;
        while (index < text.len and isWhitespaceByte(text[index])) index += 1;
    }
    if (index >= text.len or text[index] != ')') return null;
    return .{ .destination = destination, .end = index + 1 };
}

fn unescapeDestination(arena: Allocator, destination: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, destination, '\\') == null) return destination;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < destination.len) : (index += 1) {
        if (destination[index] == '\\' and index + 1 < destination.len and isAsciiPunctuation(destination[index + 1])) index += 1;
        try out.append(arena, destination[index]);
    }
    return out.items;
}

fn unescapePipes(arena: Allocator, cell: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, cell, "\\|") == null) return cell;
    return std.mem.replaceOwned(u8, arena, cell, "\\|", "|");
}

fn normaliseLabel(arena: Allocator, label: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var previous_space = true;
    for (std.mem.trim(u8, label, " \n")) |byte| {
        if (isWhitespaceByte(byte)) {
            if (!previous_space) try out.append(arena, ' ');
            previous_space = true;
            continue;
        }
        try out.append(arena, std.ascii.toLower(byte));
        previous_space = false;
    }
    return out.items;
}

/// `&`, `<`, `>` and `"` as entities.
pub fn writeEscaped(out: *Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        const replacement: ?[]const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            hard_break => "",
            else => null,
        };
        if (replacement) |entity| {
            try out.writeAll(text[start..index]);
            try out.writeAll(entity);
            start = index + 1;
        }
    }
    try out.writeAll(text[start..]);
}

fn itemHasGapBetweenBlocks(item: []const []const u8) bool {
    // A blank line inside an item counts only when content follows it and it
    // is not inside a fenced code block.
    var fence: ?Fence = null;
    var saw_content = false;
    var pending_blank = false;
    for (item) |line| {
        if (fence) |open| {
            if (closesFence(line, open)) fence = null;
            continue;
        }
        if (fenceStart(line)) |started| {
            if (pending_blank and saw_content) return true;
            fence = started;
            saw_content = true;
            continue;
        }
        if (isBlank(line)) {
            if (saw_content) pending_blank = true;
            continue;
        }
        if (pending_blank) return true;
        saw_content = true;
    }
    return false;
}
