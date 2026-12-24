//! **Words with more than one look in them** (docs/UI.md -> "Rich text"): the marks
//! between `[` and `]` taken out of a line, and what each stretch of it looks like.
//!
//! ```
//! [b]bold[/b]            [color=danger]red[/color]     [size=40]big[/size]
//! [font=Cinzel]..[/font] [style=epic]the theme's[/style]
//! [icon=art/coin.png]    [link=quest:12]the mill[/link]
//! [/] closes the last one open; [[ is a [ that is only written
//! ```
//!
//! A mark there is none of stays as it is written, and `zigame check` says so.
const std = @import("std");
const theme_mod = @import("theme.zig");

/// What stands in the words where a picture does.
pub const picture_mark = "\u{FFFC}";
/// Marks inside marks: those further in change nothing.
const max_depth: usize = 24;

/// What the marks round a stretch of words ask for; nothing is what the words
/// round it have.
pub const Look = struct {
    style: []const u8 = "",
    color: []const u8 = "",
    font: []const u8 = "",
    /// Pixels at 1080p; 0 is none said.
    size: f32 = 0,
    is_bold: bool = false,
    /// Which of the line's links it is part of, from 1; 0 is none.
    link: u16 = 0,

    pub fn eql(self: Look, other: Look) bool {
        return self.size == other.size and self.is_bold == other.is_bold and self.link == other.link and
            std.mem.eql(u8, self.style, other.style) and std.mem.eql(u8, self.color, other.color) and std.mem.eql(u8, self.font, other.font);
    }
};

/// Words that look alike, or one picture.
pub const Span = struct {
    /// A stretch of `Line.words`.
    start: u32,
    end: u32,
    look: Look = .{},
    /// The picture that stands here instead of words.
    icon: []const u8 = "",
};

pub const Line = struct {
    /// What is read, with a `picture_mark` for every picture.
    words: []const u8 = "",
    /// Every byte of `words`, in order, in exactly one of them.
    spans: []const Span = &.{},
    /// What each link stands for.
    links: []const []const u8 = &.{},

    /// The words without the pictures: what a search, a screen reader and a test read.
    pub fn plain(self: *const Line, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (std.mem.indexOf(u8, self.words, picture_mark) == null) return self.words;
        const out = try arena.alloc(u8, self.words.len);
        const left = std.mem.replacementSize(u8, self.words, picture_mark, "");
        _ = std.mem.replace(u8, self.words, picture_mark, "", out);
        return out[0..left];
    }
};

/// What is wrong with a line's marks (`zigame check`).
pub const Fault = union(enum) {
    /// `[Sword]`: there is no mark called that.
    unknown: []const u8,
    /// `[size=big]`: that mark cannot have that value.
    value: []const u8,
    /// `[b]` with nothing that closes it.
    open: []const u8,
    /// `[/b]` with nothing to close.
    stray: []const u8,
};

const Kind = enum { b, color, size, font, style, link, icon };

const Mark = struct {
    kind: Kind,
    value: []const u8 = "",

    /// Null when what stands between the brackets is no mark.
    fn of(text: []const u8) ?Mark {
        const sign = std.mem.indexOfScalar(u8, text, '=') orelse return if (std.mem.eql(u8, text, "b")) .{ .kind = .b } else null;
        const kind = std.meta.stringToEnum(Kind, std.mem.trim(u8, text[0..sign], " ")) orelse return null;
        if (kind == .b) return null;
        return .{ .kind = kind, .value = std.mem.trim(u8, text[sign + 1 ..], " ") };
    }
};

/// Whether what stands between brackets is a mark, `b` or `/b` or `link=rope`, and no words.
pub fn isMark(text: []const u8) bool {
    if (text.len != 0 and text[0] == '/') return text.len == 1 or std.meta.stringToEnum(Kind, text[1..]) != null;
    return Mark.of(text) != null;
}

const Open = struct { kind: Kind, before: Look, text: []const u8 };

/// **A line taken apart.** What is wrong goes to `faults`, when there is one.
pub fn read(arena: std.mem.Allocator, line: []const u8, faults: ?*std.ArrayList(Fault)) error{OutOfMemory}!Line {
    var reader = Reader{ .arena = arena, .faults = faults };
    try reader.words.ensureTotalCapacity(arena, line.len);
    var index: usize = 0;
    while (index < line.len) {
        const open = std.mem.indexOfScalarPos(u8, line, index, '[') orelse line.len;
        try reader.words.appendSlice(arena, line[index..open]);
        if (open == line.len) break;
        if (open + 1 < line.len and line[open + 1] == '[') {
            try reader.words.append(arena, '[');
            index = open + 2;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, line, open + 1, ']') orelse {
            try reader.words.appendSlice(arena, line[open..]);
            break;
        };
        index = close + 1;
        if (!try reader.mark(line[open + 1 .. close])) try reader.words.appendSlice(arena, line[open..index]);
    }
    try reader.end();
    for (reader.stack[0..@min(reader.depth, max_depth)]) |left| try reader.fault(.{ .open = left.text });
    return .{ .words = reader.words.items, .spans = reader.spans.items, .links = reader.links.items };
}

const Reader = struct {
    arena: std.mem.Allocator,
    faults: ?*std.ArrayList(Fault),
    words: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    links: std.ArrayList([]const u8) = .empty,
    look: Look = .{},
    /// Where the words with this look begin.
    from: u32 = 0,
    stack: [max_depth]Open = undefined,
    /// How many marks are open, those past `max_depth` included.
    depth: usize = 0,

    fn fault(self: *Reader, what: Fault) error{OutOfMemory}!void {
        if (self.faults) |faults| try faults.append(self.arena, what);
    }

    /// The words up to here have the look so far.
    fn end(self: *Reader) error{OutOfMemory}!void {
        const here: u32 = @intCast(self.words.items.len);
        if (here == self.from) return;
        try self.spans.append(self.arena, .{ .start = self.from, .end = here, .look = self.look });
        self.from = here;
    }

    /// False when it is no mark: its letters are words like any other.
    fn mark(self: *Reader, text: []const u8) error{OutOfMemory}!bool {
        if (text.len != 0 and text[0] == '/') {
            if (text.len > 1 and std.meta.stringToEnum(Kind, text[1..]) == null) {
                try self.fault(.{ .unknown = text });
                return false;
            }
            try self.close(text[1..]);
            return true;
        }
        const found = Mark.of(text) orelse {
            try self.fault(.{ .unknown = text });
            return false;
        };
        try self.end();
        if (found.kind == .icon) {
            // A row that says no picture has none here either.
            if (found.value.len == 0) return true;
            try self.words.appendSlice(self.arena, picture_mark);
            const here: u32 = @intCast(self.words.items.len);
            try self.spans.append(self.arena, .{ .start = self.from, .end = here, .look = self.look, .icon = found.value });
            self.from = here;
            return true;
        }
        if (self.depth < max_depth) self.stack[self.depth] = .{ .kind = found.kind, .before = self.look, .text = text };
        self.depth += 1;
        if (self.depth > max_depth) return true;
        switch (found.kind) {
            .b => self.look.is_bold = true,
            .color => if (found.value.len != 0) {
                self.look.color = found.value;
            },
            .font => if (found.value.len != 0) {
                self.look.font = found.value;
            },
            // A style is a whole look: what was said before it is not mixed in.
            .style => if (found.value.len != 0) {
                self.look = .{ .style = found.value, .link = self.look.link };
            },
            .size => {
                const size = std.fmt.parseFloat(f32, found.value) catch 0;
                if (size > 0 and size <= theme_mod.max_style_size) self.look.size = size else try self.fault(.{ .value = text });
            },
            .link => if (found.value.len != 0) {
                if (self.links.items.len < std.math.maxInt(u16)) {
                    try self.links.append(self.arena, found.value);
                    self.look.link = @intCast(self.links.items.len);
                }
            },
            .icon => unreachable,
        }
        return true;
    }

    /// `[/]` closes the last one; `[/color]` the last colour, with what was opened
    /// inside it and never closed.
    fn close(self: *Reader, name: []const u8) error{OutOfMemory}!void {
        if (self.depth > max_depth) {
            self.depth -= 1;
            return;
        }
        var at = self.depth;
        while (at > 0) : (at -= 1) if (name.len == 0 or std.mem.eql(u8, name, @tagName(self.stack[at - 1].kind))) break;
        if (at == 0) return self.fault(.{ .stray = name });
        try self.end();
        for (self.stack[at..self.depth]) |left| try self.fault(.{ .open = left.text });
        self.depth = at - 1;
        self.look = self.stack[self.depth].before;
    }
};

test {
    _ = @import("rich_tests.zig");
}
