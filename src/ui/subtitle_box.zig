//! **How a subtitle looks** (docs/AUDIO.md → "Subtitles"): a dark box in the
//! middle of the window's lower edge with who speaks, in their own color, over
//! what they say, and an arrow to a voice that is out of the picture.
//!
//! Made as ordinary widgets (`layout.Node`), so the editor, the game's window,
//! a screenshot and the browser paint the same ones. Nothing here has a font,
//! so the lines are broken by how wide letters usually are, a little on the
//! wide side, and as evenly as they can be.
const std = @import("std");
const layout = @import("layout.zig");
const bindings = @import("bindings.zig");
const button_run = @import("button_run.zig");
const button_names = @import("../runtime/button_names.zig");
const subtitles = @import("../runtime/subtitles.zig");
const file = @import("../project/subtitles.zig");
const letters = @import("../util/letters.zig");

const Node = layout.Node;
const Rect = layout.Rect;

/// The letters, pixels at 1080p, before the player's own size.
const text_size: f32 = 38;
/// How wide a letter is in a line of them, and one that is as wide as tall, in
/// the letters' height.
const letter: f32 = 0.6;
const wide_letter: f32 = 1.05;
/// The widest a line gets: about 42 letters, and no more than this share of the
/// window.
const longest_line: f32 = 42 * letter;
const window_share: f32 = 0.92;
/// The line an upright window has room for at least, before the player's own
/// size: about 28 letters.
const upright_line: f32 = 28 * letter;
/// How far down the next line of words begins, and the speaker's name, in the
/// letters' height.
const line_step: f32 = 1.28;
const name_share: f32 = 0.8;
/// The room round the words, pixels at 1080p.
const room_x: f32 = 26;
const room_y: f32 = 12;
/// Between two boxes, and from the window's edge.
const between: f32 = 8;
const from_edge: f32 = 64;
/// The arrow, in the letters' height.
const arrow_width: f32 = 1.3;
/// The most of the window's height they take: the oldest go first, and one
/// that is taller alone is written smaller.
const most_tall: f32 = 0.5;
/// Where the rest of a long name was.
const dots = "…";
/// The words have a dark rim, for a player who wants no box.
const rim: f32 = 2;
const words_color: [4]f32 = .{ 1, 1, 1, 1 };
const rim_color: [4]f32 = .{ 0, 0, 0, 0.9 };

/// Where to turn to see what speaks.
pub const Turn = enum { none, left, right, behind };

/// One line somebody says.
pub const Line = struct {
    text: []const u8,
    /// "" is nobody, or a player who does not want to read it.
    speaker: []const u8 = "",
    color: [3]f32 = .{ 1, 1, 1 },
    turn: Turn = .none,
};

pub const Look = struct {
    width: u32,
    height: u32,
    font: []const u8 = "",
    /// How much larger the player wants them.
    larger: f32 = 1,
    /// How dark the box is, 0 to 1.
    background: f32 = 0.6,
    place: file.Place = .bottom,
    /// How much of the window is dark at its lower and its upper edge, below and over a
    /// film's picture, in its pixels.
    dark: f32 = 0,
    /// How much of it, at the edge they stand at, has something else on it: the box of
    /// whoever speaks.
    taken: f32 = 0,
};

/// The words of one box as they are drawn. The widgets borrow them, so it
/// stays where it is until they are painted.
pub const Drawn = struct {
    /// A break takes the place of a space, or stands between two letters.
    words: [bindings.max_line * 2]u8 = undefined,
    words_len: u16 = 0,
    name: [bindings.max_line]u8 = undefined,
    name_len: u8 = 0,
    arrow: [button_run.max_len]u8 = undefined,
    arrow_len: u8 = 0,
    lines: u8 = 0,
    /// Whether a line ends inside a word.
    torn: bool = false,
    /// Its widest line, in the letters' height.
    widest: f32 = 0,

    pub fn text(self: *const Drawn) []const u8 {
        return self.words[0..self.words_len];
    }

    fn speaker(self: *const Drawn) []const u8 {
        return self.name[0..self.name_len];
    }

    fn turn(self: *const Drawn) []const u8 {
        return self.arrow[0..self.arrow_len];
    }
};

/// **The boxes for `lines`**, the oldest first, into `out`; `drawn` keeps
/// their words.
pub fn append(allocator: std.mem.Allocator, out: *std.ArrayList(Node), drawn: *[subtitles.max_rows]Drawn, lines: []const Line, look: Look) error{OutOfMemory}!void {
    const wide: f32 = @floatFromInt(look.width);
    const tall: f32 = @floatFromInt(look.height);
    const pixel = pixelOf(look);
    const count = @min(lines.len, drawn.len);
    if (count == 0) return;
    const size = sizeFor(drawn[0..count], lines[0..count], look);
    for (lines[0..count], drawn[0..count]) |*line, *kept| keep(kept, line, lineRoom(size, line, look));

    // From the edge inwards, the newest nearest to it.
    var boxes: [subtitles.max_rows]Rect = undefined;
    var used: f32 = 0;
    var first = count;
    while (first > 0) {
        const box = boxOf(&drawn[first - 1], size, pixel);
        if (first < count and used + box[1] > tall * most_tall) break;
        first -= 1;
        boxes[first] = .{ .x = (wide - box[0]) / 2, .y = used, .w = box[0], .h = box[1] };
        used += box[1] + between * pixel;
    }
    const edge = edgeFor(used - between * pixel, pixel, look);
    for (boxes[first..count]) |*box| box.y = switch (look.place) {
        .bottom => tall - edge - box.y - box.h,
        .top => edge + box.y,
    };
    // As they were said, which is how a list of the widgets is read.
    for (first..count) |index| try appendBox(allocator, out, &drawn[index], &lines[index], boxes[index], size, pixel, look);
}

/// How far from the edge they begin, `used` tall in all: all of them in the dark beside
/// a film's picture where that has room, else all of them on the picture. Half of a line
/// on either is hard to read and looks like a mistake.
fn edgeFor(used: f32, pixel: f32, look: Look) f32 {
    const usual = from_edge * layout.scaleFor(look.height);
    if (look.taken > 0) return @max(usual, look.taken + between * pixel);
    if (!(look.dark > 0)) return usual;
    if (used + 2 * between * pixel <= look.dark) return (look.dark - used) / 2;
    return @max(usual, look.dark + between * pixel);
}

/// How large a pixel at 1080p is here: by the window's height, as everything
/// on a screen, and in an upright one by its width, or its lines would have
/// room for a word each.
fn pixelOf(look: Look) f32 {
    const wide = @as(f32, @floatFromInt(look.width)) * window_share;
    return @min(layout.scaleFor(look.height), wide / ((upright_line + 2 * arrow_width) * text_size + 2 * room_x));
}

/// The letters as large as the player wants them. Smaller where the newest
/// line has no room in this window otherwise, and where a word would be broken
/// in two, as long as they stay as large as everybody has them.
fn sizeFor(drawn: []Drawn, lines: []const Line, look: Look) f32 {
    const plain = text_size * pixelOf(look);
    const wanted = @max(1, plain * std.math.clamp(look.larger, 1, 4));
    const inside = largest(.inside, 1, wanted, drawn, lines, look);
    const whole = largest(.whole, @min(plain, inside), inside, drawn, lines, look);
    return if (holds(.whole, whole, drawn, lines, look)) whole else inside;
}

const Rule = enum {
    /// The newest line's box is in the window, and leaves the game its half.
    inside,
    /// No line ends inside a word.
    whole,
};

/// The largest letters up to `most` that `rule` holds for; `least` when it
/// holds for none.
fn largest(rule: Rule, least: f32, most: f32, drawn: []Drawn, lines: []const Line, look: Look) f32 {
    if (holds(rule, most, drawn, lines, look)) return most;
    var small = least;
    var large = most;
    for (0..8) |_| {
        const middle = (small + large) / 2;
        if (holds(rule, middle, drawn, lines, look)) small = middle else large = middle;
    }
    return small;
}

fn holds(rule: Rule, size: f32, drawn: []Drawn, lines: []const Line, look: Look) bool {
    const newest = lines.len - 1;
    for (lines, drawn, 0..) |*line, *kept, index| {
        if (rule == .inside and index != newest) continue;
        const most = lineRoom(size, line, look);
        breakLines(kept, line.text, most);
        if (rule == .whole) {
            if (kept.torn) return false;
            continue;
        }
        keepName(kept, line, most);
        const box = boxOf(kept, size, pixelOf(look));
        // A button in the words may be wider than a line.
        if (box[0] > @ceil(@as(f32, @floatFromInt(look.width)) * window_share) or box[1] > @as(f32, @floatFromInt(look.height)) * most_tall) return false;
    }
    return true;
}

/// How wide a line may be, in the letters' height, beside the arrows it has.
fn lineRoom(size: f32, line: *const Line, look: Look) f32 {
    const room = @as(f32, @floatFromInt(look.width)) * window_share - 2 * room_x * pixelOf(look);
    const arrows: f32 = if (line.turn == .none) 0 else 2 * arrow_width;
    return @max(1, @min(longest_line, room / size - arrows));
}

fn boxOf(drawn: *const Drawn, size: f32, pixel: f32) [2]f32 {
    const arrows: f32 = if (drawn.arrow_len > 0) 2 * arrow_width * size else 0;
    const name: f32 = if (drawn.name_len > 0) name_share * size * line_step else 0;
    const widest = @max(drawn.widest, widthOf(drawn.speaker()) * name_share);
    const lines: f32 = @floatFromInt(drawn.lines);
    return .{ @ceil(widest * size + 2 * room_x * pixel + arrows), @ceil(lines * size * line_step + name + 2 * room_y * pixel) };
}

fn appendBox(allocator: std.mem.Allocator, out: *std.ArrayList(Node), drawn: *const Drawn, line: *const Line, box: Rect, size: f32, pixel: f32, look: Look) error{OutOfMemory}!void {
    const background = std.math.clamp(look.background, 0, 1);
    if (background > 0) try out.append(allocator, .{
        .kind = .panel,
        .name = "Subtitle",
        .rect = box.snapped(),
        .content = box.snapped(),
        .color = .{ 0, 0, 0, background },
        .radius = 10 * pixel,
    });
    // Letters wider than was reckoned run past the box, and are not cut off.
    const loose = size;
    var words: Node = .{
        .kind = .text,
        .name = "Subtitle.words",
        .font = look.font,
        .text = drawn.text(),
        .text_size = @round(size),
        .text_color = words_color,
        .wrap = false,
        .outline = @max(1, @round(rim * pixel)),
        .outline_color = rim_color,
    };
    var top = box.y + room_y * pixel;
    if (drawn.name_len > 0) {
        const high = name_share * size * line_step;
        var name = words;
        name.name = "Subtitle.speaker";
        name.text = drawn.speaker();
        name.text_size = @round(size * name_share);
        name.text_color = .{ line.color[0], line.color[1], line.color[2], 1 };
        name.bold = true;
        name.rect = (Rect{ .x = box.x - loose, .y = top, .w = box.w + 2 * loose, .h = high }).snapped();
        name.content = name.rect;
        try out.append(allocator, name);
        top += high;
    }
    words.rect = (Rect{ .x = box.x - loose, .y = top, .w = box.w + 2 * loose, .h = box.bottom() - room_y * pixel - top }).snapped();
    words.content = words.rect;
    try out.append(allocator, words);
    if (drawn.arrow_len == 0) return;
    var arrow = words;
    arrow.name = "Subtitle.turn";
    arrow.text = drawn.turn();
    // Behind is a turn either way.
    for ([_]Turn{ .left, .right }) |side| {
        if (line.turn != side and line.turn != .behind) continue;
        const x = if (side == .left) box.x + room_x * pixel / 2 else box.right() - room_x * pixel / 2 - arrow_width * size;
        arrow.rect = (Rect{ .x = x, .y = box.y, .w = arrow_width * size, .h = box.h }).snapped();
        arrow.content = arrow.rect;
        try out.append(allocator, arrow);
    }
}

/// Who speaks, as much of it as a line has room for, and the arrow.
fn keepName(drawn: *Drawn, line: *const Line, most: f32) void {
    const name = letters.whole(line.speaker, drawn.name.len);
    var kept = name.len;
    if (widthOf(name) * name_share > most) {
        kept = 0;
        var width = letter;
        while (kept < name.len) {
            const end = button_run.next(name, kept);
            width += pieceWidth(name[kept..end]);
            if (width * name_share > most or end + dots.len > drawn.name.len) break;
            kept = end;
        }
    }
    @memcpy(drawn.name[0..kept], name[0..kept]);
    if (kept < name.len) {
        @memcpy(drawn.name[kept..][0..dots.len], dots);
        kept += dots.len;
    }
    drawn.name_len = @intCast(kept);
    drawn.arrow_len = 0;
    if (line.turn != .none) {
        var writer: std.Io.Writer = .fixed(&drawn.arrow);
        button_run.write(&writer, .{ .shape = .arrow, .mark = switch (line.turn) {
            .none, .behind => .down,
            .left => .left,
            .right => .right,
        } }) catch {};
        drawn.arrow_len = @intCast(writer.buffered().len);
    }
}

/// What a box shows, kept where its widgets can borrow it.
fn keep(drawn: *Drawn, line: *const Line, most: f32) void {
    keepName(drawn, line, most);
    // As few lines as they fit in, and those as even as they can be.
    breakLines(drawn, line.text, most);
    const lines = drawn.lines;
    const torn = drawn.torn;
    if (lines < 2) return;
    var narrower = most;
    while (narrower > most / 4) {
        narrower -= most / 24;
        breakLines(drawn, line.text, narrower);
        if (drawn.lines == lines and drawn.torn == torn) continue;
        narrower += most / 24;
        break;
    }
    breakLines(drawn, line.text, narrower);
}

/// `text` in lines at most `most` wide, into `drawn`.
fn breakLines(drawn: *Drawn, text: []const u8, most: f32) void {
    drawn.words_len = 0;
    drawn.lines = if (text.len == 0) 0 else 1;
    drawn.torn = false;
    drawn.widest = 0;
    var width: f32 = 0;
    var last: []const u8 = "";
    // Where the line could be broken last, how wide it was before it, and how
    // wide the piece at the break is.
    var gap: ?usize = null;
    var before_gap: f32 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const end = button_run.next(text, at);
        const piece = text[at..end];
        at = end;
        if (drawn.words_len + piece.len + 1 > drawn.words.len) break;
        defer last = piece;
        if (piece[0] == '\n') {
            endLine(drawn, width);
            put(drawn, piece);
            width = 0;
            gap = null;
            continue;
        }
        const one = pieceWidth(piece);
        if (piece[0] == ' ') {
            // A line does not begin with one, and one it has no room for is
            // where it ends.
            if (width == 0) continue;
            if (width + one > most) {
                endLine(drawn, width);
                put(drawn, "\n");
                width = 0;
                gap = null;
                continue;
            }
            gap = drawn.words_len;
            before_gap = width;
        } else if (width + one > most and width > 0) {
            if (gap) |space| {
                // What is after the gap goes to the next line, whole.
                drawn.words[space] = '\n';
                endLine(drawn, before_gap);
                width -= before_gap + letter;
            } else {
                drawn.torn = drawn.torn or (isOfWord(last) and isOfWord(piece));
                endLine(drawn, width);
                put(drawn, "\n");
                width = 0;
            }
            gap = null;
        }
        put(drawn, piece);
        width += one;
        // Between two of these there is no space to break at.
        if (subtitles.isWide(piece)) gap = null;
    }
    drawn.widest = @max(drawn.widest, width);
}

fn endLine(drawn: *Drawn, width: f32) void {
    drawn.widest = @max(drawn.widest, width);
    drawn.lines +|= 1;
}

fn put(drawn: *Drawn, piece: []const u8) void {
    @memcpy(drawn.words[drawn.words_len..][0..piece.len], piece);
    drawn.words_len += @intCast(piece.len);
}

/// How wide a letter is, or a button drawn in the line, in the letters' height.
/// One that stands on the letter before it takes no room, so no line begins
/// with it.
fn pieceWidth(piece: []const u8) f32 {
    if (button_run.has(piece)) return button_run.width(piece, letter);
    if (subtitles.isWide(piece)) return wide_letter;
    return if (letters.isMark(piece)) 0 else letter;
}

/// Whether two of these with no space between them are one word, which a
/// language that writes no spaces cannot say.
fn isOfWord(piece: []const u8) bool {
    return !button_run.has(piece) and !subtitles.isWide(piece) and !letters.hasNoSpaces(piece);
}

fn widthOf(line: []const u8) f32 {
    var sum: f32 = 0;
    var at: usize = 0;
    while (at < line.len) {
        const end = button_run.next(line, at);
        sum += pieceWidth(line[at..end]);
        at = end;
    }
    return sum;
}

test {
    _ = @import("subtitle_box_tests.zig");
}
