//! **The read-only script view**:
//! the script a runtime error came from, in a
//! transient sheet over the chat column (D10 — never chrome), with the line
//! numbers, the failing line marked and scrolled into view, the error in
//! words above it, and the three things worth doing about it — **Select** the
//! entity, **Explain** (the agent, two sentences, a turn that cannot write) and
//! **Fix it** (the same turn the error card sends).
//!
//! Read-only on purpose: the file is the agent's and the person's editor's to
//! change, and a view that could be typed into would be a second, worse editor
//! for the one file the agent is about to be asked to fix.
//!
//! Syntax-light, not syntax-highlit: keywords, strings, comments and numbers,
//! by a lexer that carries one bit of state between lines (a block comment or
//! a long string is still open) and never allocates. A window of lines around
//! the failing one is drawn (`window_lines` either side), so a long script
//! costs the same as a short one.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const Project = @import("../project/project.zig").Project;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const close_tag = "script-sheet-close";
pub const select_tag = "script-sheet-select";
pub const explain_tag = "script-sheet-explain";
pub const fix_tag = "script-sheet-fix";
/// The failing line's row, so a test can ask whether it is in view.
pub const error_line_tag = "script-sheet-error-line";
/// The sheet's scrolling viewport.
pub const viewport_tag = "script-sheet-viewport";

/// Largest script the sheet reads.
pub const max_file_bytes: usize = 512 * 1024;
/// Lines drawn either side of the failing one.
pub const window_lines: usize = 60;
/// Most spans one line is split into; the rest of a very long line is plain.
pub const max_spans: usize = 96;
/// Widest the sheet grows, in logical pixels.
const sheet_max_width: f32 = 640;

// ─── The lexer ──────────────────────────────────────────────────────────────

pub const TokenKind = enum { plain, keyword, string, comment, number };

pub const Span = struct {
    start: usize,
    end: usize,
    kind: TokenKind,
};

/// What is still open at the end of a line.
pub const LexState = enum { code, block_comment, long_string };

const keywords = [_][]const u8{
    "and", "break", "do",  "else", "elseif", "end",    "false",  "for",  "function", "goto",  "if",
    "in",  "local", "nil", "not",  "or",     "repeat", "return", "then", "true",     "until", "while",
};

fn isKeyword(word: []const u8) bool {
    for (keywords) |keyword| {
        if (std.mem.eql(u8, keyword, word)) return true;
    }
    return false;
}

fn isIdentStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn isIdent(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Split `line` into spans that cover it exactly, in order. `state` carries
/// a block comment or a long string across lines. Spans past `out.len` are
/// folded into one plain span to the end of the line.
pub fn tokenizeLine(line: []const u8, state: *LexState, out: []Span) []Span {
    var count: usize = 0;
    var index: usize = 0;
    const Push = struct {
        fn push(spans: []Span, total: *usize, start: usize, end: usize, kind: TokenKind) void {
            if (end <= start) return;
            // Merge with the previous span of the same kind (runs of plain).
            if (total.* > 0 and spans[total.* - 1].kind == kind and spans[total.* - 1].end == start) {
                spans[total.* - 1].end = end;
                return;
            }
            if (total.* == spans.len) {
                spans[total.* - 1].end = end;
                spans[total.* - 1].kind = .plain;
                return;
            }
            spans[total.*] = .{ .start = start, .end = end, .kind = kind };
            total.* += 1;
        }
    };
    if (out.len == 0) return out[0..0];

    // An open block comment or long string runs until `]]` (or all line).
    if (state.* != .code) {
        const kind: TokenKind = if (state.* == .block_comment) .comment else .string;
        if (std.mem.indexOf(u8, line, "]]")) |close| {
            Push.push(out, &count, 0, close + 2, kind);
            index = close + 2;
            state.* = .code;
        } else {
            Push.push(out, &count, 0, line.len, kind);
            return out[0..count];
        }
    }

    while (index < line.len) {
        const byte = line[index];
        if (byte == '-' and index + 1 < line.len and line[index + 1] == '-') {
            // A comment: to the end of the line, or a block `--[[ … ]]`.
            if (std.mem.startsWith(u8, line[index + 2 ..], "[[")) {
                if (std.mem.indexOf(u8, line[index + 4 ..], "]]")) |close| {
                    const end = index + 4 + close + 2;
                    Push.push(out, &count, index, end, .comment);
                    index = end;
                    continue;
                }
                state.* = .block_comment;
            }
            Push.push(out, &count, index, line.len, .comment);
            return out[0..count];
        }
        if (byte == '"' or byte == '\'') {
            var end = index + 1;
            while (end < line.len) : (end += 1) {
                if (line[end] == '\\') {
                    end += 1;
                    continue;
                }
                if (line[end] == byte) {
                    end += 1;
                    break;
                }
            }
            end = @min(end, line.len);
            Push.push(out, &count, index, end, .string);
            index = end;
            continue;
        }
        if (byte == '[' and index + 1 < line.len and line[index + 1] == '[') {
            if (std.mem.indexOf(u8, line[index + 2 ..], "]]")) |close| {
                const end = index + 2 + close + 2;
                Push.push(out, &count, index, end, .string);
                index = end;
                continue;
            }
            state.* = .long_string;
            Push.push(out, &count, index, line.len, .string);
            return out[0..count];
        }
        if (std.ascii.isDigit(byte) or (byte == '.' and index + 1 < line.len and std.ascii.isDigit(line[index + 1]))) {
            var end = index + 1;
            while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '.')) end += 1;
            Push.push(out, &count, index, end, .number);
            index = end;
            continue;
        }
        if (isIdentStart(byte)) {
            var end = index + 1;
            while (end < line.len and isIdent(line[end])) end += 1;
            Push.push(out, &count, index, end, if (isKeyword(line[index..end])) .keyword else .plain);
            index = end;
            continue;
        }
        Push.push(out, &count, index, index + 1, .plain);
        index += 1;
    }
    return out[0..count];
}

// ─── The sheet ──────────────────────────────────────────────────────────────

/// What a sheet is opened on: one script failure, as the error card has it.
pub const Spec = struct {
    /// Project-relative script path.
    path: []const u8,
    /// 1-based line the runtime named, when it named one.
    line: ?u32,
    /// The error, without the `path:line:` prefix.
    message: []const u8,
    /// Where, in words: `update · Enemy`.
    context: []const u8,
    entity: Entity,
    /// "" when the entity has no name.
    entity_name: []const u8,
    /// What Fix it sends (the error card's own prompt).
    prompt: []const u8,
};

pub const Sheet = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    line: ?u32,
    message: []const u8,
    context: []const u8,
    entity: Entity,
    entity_name: []const u8,
    prompt: []const u8,
    /// The file, one entry per line (no line terminators).
    lines: []const []const u8,
    /// The file could not be read; the sheet says so instead of a listing.
    missing: bool = false,
    /// Where the failing line's row landed in the list last frame, and
    /// whether the list has been scrolled to it yet.
    error_row_y: ?f32 = null,
    scrolled: bool = false,
    /// Take the keyboard on the first frame: true when a click opened it,
    /// false when an error did — the game keeps the keys it was playing with.
    focus_on_open: bool = true,
    fix_requested: bool = false,
    explain_requested: bool = false,

    /// Read the script and build the sheet. A file that cannot be read is a
    /// sheet that says so (`missing`), never an error: the card it came from
    /// still has the message.
    pub fn open(allocator: std.mem.Allocator, project: *const Project, spec: Spec) !Sheet {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var sheet: Sheet = .{
            .arena = undefined,
            .path = try arena.dupe(u8, spec.path),
            .line = spec.line,
            .message = try arena.dupe(u8, spec.message),
            .context = try arena.dupe(u8, spec.context),
            .entity = spec.entity,
            .entity_name = try arena.dupe(u8, spec.entity_name),
            .prompt = try arena.dupe(u8, spec.prompt),
            .lines = &.{},
        };
        if (project.readFile(arena, spec.path, max_file_bytes)) |bytes| {
            var list: std.ArrayList([]const u8) = .empty;
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |raw| try list.append(arena, std.mem.trimEnd(u8, raw, "\r"));
            // A file ending in a newline has no line after it.
            if (list.items.len > 0 and list.items[list.items.len - 1].len == 0) _ = list.pop();
            sheet.lines = list.items;
        } else |_| {
            sheet.missing = true;
        }
        sheet.arena = arena_state;
        return sheet;
    }

    pub fn deinit(self: *Sheet) void {
        self.arena.deinit();
    }

    /// `scripts/enemy.lua:12`, or the path alone.
    pub fn location(self: *const Sheet, buffer: []u8) []const u8 {
        if (self.line) |line| return std.fmt.bufPrint(buffer, "{s}:{d}", .{ self.path, line }) catch self.path;
        return self.path;
    }

    /// **What Explain asks** (caller frees): two sentences for a person who
    /// is not a programmer, and nothing changed — the failing line and the
    /// few around it are in the prompt, so the answer needs no tool at all.
    /// The words ask; the turn's permissions are what enforce it.
    pub fn explainPrompt(self: *const Sheet, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        var location_buffer: [320]u8 = undefined;
        try writer.print(
            "Explain this script error in two sentences for someone who is not a programmer: what went wrong, and why it happened. Do not change anything — no edits, no tools that change the game or a file; this turn is read-only.\n\n{s}: {s}",
            .{ self.location(&location_buffer), self.message },
        );
        if (self.context.len > 0) try writer.print(" ({s})", .{self.context});
        try writer.writeAll("\n");
        if (self.line) |line| {
            const failing: usize = line;
            if (failing >= 1 and failing <= self.lines.len) {
                const first = failing -| 3;
                const last = @min(self.lines.len, failing + 2);
                try writer.writeAll("\n```lua\n");
                for (self.lines[first..last], first + 1..) |text, number| {
                    try writer.print("{s}{d:>4}  {s}\n", .{ if (number == failing) ">" else " ", number, text });
                }
                try writer.writeAll("```\n");
            }
        }
        return out.toOwnedSlice();
    }

    /// The lines the sheet draws: a window around the failing one.
    fn window(self: *const Sheet) struct { first: usize, last: usize } {
        const failing: usize = if (self.line) |line| @max(line, 1) - 1 else 0;
        const first = failing -| window_lines;
        const last = @min(self.lines.len, failing + window_lines + 1);
        return .{ .first = @min(first, last), .last = last };
    }
};

/// What a click on the sheet asked for; the chat pane does it after the frame.
pub const Action = enum { none, close, select, explain, fix };

/// What the pane tells the sheet about the agent behind it.
pub const Availability = struct {
    /// A turn can be sent (a live agent is running, or the demo answers).
    fix: bool,
    /// …and it can be a READ-ONLY one (`Capabilities.read_only_turns`).
    explain: bool,
};

/// Draw the sheet over the chat `column` (physical). Answers the click.
pub fn draw(sheet: *Sheet, column: dvui.Rect.Physical, scene: ds.GlassSceneHandle, can: Availability) Action {
    const theme = ds.tokens.current;
    var action: Action = .none;
    const natural = dvui.windowRectScale().rectFromPhysical(column);
    const margin = theme.space_sm;
    const rect: dvui.Rect = .{
        .x = natural.x + margin,
        .y = natural.y + margin,
        .w = @min(@max(natural.w - margin * 2, 0), sheet_max_width),
        .h = @max(natural.h - margin * 2, 0),
    };
    var panel = ds.glass(@src())
        .rect(rect)
        .scene(scene)
        .gap(layout.snap(theme.space_sm))
        .padding(layout.snap(theme.space_md))
        .radius(theme.radius_lg)
        .draw();
    defer panel.deinit();
    if (panel.floater) |floating| {
        const id = floating.data().id;
        if (dvui.firstFrame(id) and sheet.focus_on_open) dvui.focusSubwindow(id, null);
        const bounds = floating.data().rectScale().r;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            if (event.evt.mouse.action == .press and bounds.contains(event.evt.mouse.p)) dvui.focusSubwindow(id, event.num);
        }
    }

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer header.deinit();
        ds.icon(@src(), ds.Source.namedIcon("circle-alert", ds.icons.circle_alert)).style(.danger).size(.md).gravityY(0.5).draw();
        var location_buffer: [320]u8 = undefined;
        dvui.labelNoFmt(@src(), sheet.location(&location_buffer), .{ .ellipsize = true }, .{
            .font = ds.fontMonoMedium(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        if (ds.iconButton(@src(), "close_script", ds.icons.x).variant(.ghost).size(.sm).tag(close_tag).draw()) action = .close;
    }
    {
        // The error in words, and where: one block, so its lines stack as a
        // column of their own — as tall as its text, rounded up to a whole
        // physical pixel so the listing under it starts on one.
        const words_src = @src();
        var words = dvui.box(words_src, .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snappedHeight(words_src, 0, 0) },
        });
        defer words.deinit();
        drawWrapped(@src(), sheet.message, ds.font(theme.font_size_md), theme.destructive);
        if (sheet.context.len > 0) {
            dvui.labelNoFmt(@src(), sheet.context, .{ .ellipsize = true }, .{
                .font = ds.font(theme.font_size_sm),
                .color_text = .{ .color = theme.text_muted },
                .expand = .horizontal,
            });
        }
    }

    {
        // dvui's scroll container reports its whole content height as its
        // minimum; this box caps what the listing can claim (the history
        // sheet's trick) so the footer keeps its place.
        var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
            .tag = viewport_tag,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
        });
        defer viewport.deinit();
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        if (!sheet.scrolled) {
            if (sheet.error_row_y) |row_y| {
                // A third of the way down, so the lines before it read as
                // what led up to it.
                const target = @max(0, row_y - viewport.data().contentRect().h / 3);
                scroll.sa.si.scrollToOffset(.vertical, layout.snapDown(@min(target, scroll.sa.si.scrollMax(.vertical))));
                sheet.scrolled = true;
            }
        }
        drawListing(sheet);
    }

    {
        // The footer in a box of its own: its buttons are not a row of the
        // header's grid (`ui_lint.column` compares the rows of one container,
        // and would ask the spacer to start where the location does).
        var bottom = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer bottom.deinit();
        var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer footer.deinit();
        // Every label button in a snapped cell (the error card's rule): a
        // width that comes from a font is a fraction, and everything after it
        // in the row would inherit it.
        if (sheet.entity_name.len > 0) {
            var select_buffer: [96]u8 = undefined;
            const label = std.fmt.bufPrint(&select_buffer, "Select {s}", .{sheet.entity_name}) catch "Select";
            var cell = layout.snappedCell(@src(), 0);
            const pressed = layout.button(@src(), label, .ghost).tag(select_tag).expand(.horizontal).draw();
            cell.deinit();
            if (pressed) action = .select;
        }
        ds.spacer(@src());
        {
            const explain_label: []const u8 = if (sheet.explain_requested) "Explaining…" else "Explain";
            var cell = layout.snappedCell(@src(), 1);
            const pressed = layout.button(@src(), explain_label, .ghost)
                .tag(explain_tag)
                .disabled(sheet.explain_requested or !can.explain)
                .expand(.horizontal)
                .draw();
            cell.deinit();
            if (pressed) {
                sheet.explain_requested = true;
                action = .explain;
            }
        }
        {
            const fix_label: []const u8 = if (sheet.fix_requested) "Sent to the agent" else "Fix it";
            var cell = layout.snappedCell(@src(), 2);
            const pressed = layout.button(@src(), fix_label, .outlined)
                .tag(fix_tag)
                .textColor(theme.onDangerSoft())
                .disabled(sheet.fix_requested or !can.fix or sheet.prompt.len == 0)
                .expand(.horizontal)
                .draw();
            cell.deinit();
            if (pressed) {
                sheet.fix_requested = true;
                action = .fix;
            }
        }
    }
    return action;
}

/// The numbered lines, the failing one marked.
fn drawListing(sheet: *Sheet) void {
    const theme = ds.tokens.current;
    var list = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(0, layout.snap(theme.space_2xs)),
    });
    defer list.deinit();
    if (sheet.missing) {
        var buffer: [320]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{s} could not be read — it may have been moved or deleted.", .{sheet.path}) catch "the script could not be read";
        drawWrapped(@src(), text, ds.font(theme.font_size_sm), theme.text_muted);
        return;
    }
    const range = sheet.window();
    const failing: ?usize = if (sheet.line) |line| @as(usize, line) else null;
    const mono = ds.fontMono(theme.font_size_sm);
    // The gutter is as wide as the widest number it shows, on the grid.
    var widest_buffer: [12]u8 = undefined;
    const widest = std.fmt.bufPrint(&widest_buffer, "{d}", .{@max(range.last, 1)}) catch "9999";
    const gutter = layout.snapUp(mono.textSize(widest).w);
    const code_font = ds.fontMono(theme.font_size_sm);

    // Lex from the top of the file so a block comment opened above the window
    // is still a comment inside it.
    var state: LexState = .code;
    var spans: [max_spans]Span = undefined;
    for (sheet.lines[0..range.first]) |text| _ = tokenizeLine(text, &state, &spans);

    for (sheet.lines[range.first..range.last], range.first + 1..) |text, number| {
        const is_error = failing != null and number == failing.?;
        // As tall as its text, rounded up to a physical pixel, so a hundred
        // lines do not add up to a fraction.
        const row_src = @src();
        var row = dvui.box(row_src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = number,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snappedHeight(row_src, number, 0) },
            .padding = ds.paddingXY(layout.snap(theme.space_sm), 0),
            .background = is_error,
            .color_fill = .{ .color = theme.dangerWash() },
            .tag = if (is_error) error_line_tag else null,
        });
        // Only once the rows have been measured: on their first frame every
        // row is laid out at no height, so the failing one reads as near the
        // top and the view would stay there.
        if (is_error and dvui.minSizeGet(row.data().id) != null) sheet.error_row_y = row.data().rect.y;
        var number_buffer: [12]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&number_buffer, "{d}", .{number}) catch "", .{}, .{
            .id_extra = number,
            .font = mono,
            .color_text = .{ .color = if (is_error) theme.destructive else theme.text_ghost },
            .min_size_content = .{ .w = gutter, .h = 0 },
            .gravity_x = 1,
            .padding = dvui.Rect.all(0),
        });
        var code = dvui.textLayout(@src(), .{ .break_lines = false }, .{
            .id_extra = number,
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = code_font,
            .color_text = .{ .color = theme.text_secondary },
        });
        for (tokenizeLine(text, &state, &spans)) |span| {
            code.addText(text[span.start..span.end], .{ .color_text = .{ .color = colorOf(span.kind) } });
        }
        // An empty line still has a line's height.
        if (text.len == 0) code.addText(" ", .{});
        code.deinit();
        row.deinit();
    }
}

fn colorOf(kind: TokenKind) dvui.Color {
    const theme = ds.tokens.current;
    return switch (kind) {
        .plain => theme.text_secondary,
        .keyword => theme.accent,
        .string => theme.success,
        .comment => theme.text_muted,
        .number => theme.warning,
    };
}

fn drawWrapped(src: std.builtin.SourceLocation, text: []const u8, text_font: dvui.Font, color: dvui.Color) void {
    var wrapped = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = text_font,
        .color_text = .{ .color = color },
    });
    defer wrapped.deinit();
    wrapped.addText(text, .{});
}

test {
    _ = @import("script_sheet_tests.zig");
}
