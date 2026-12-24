//! **What a button's picture is made of** (docs/CONTROLS.md → "Button
//! prompts"): our own drawing of a key, a round button, a trigger, a stick, a
//! cross, a mouse, as a few boxes, shapes and lines.
//!
//! Pure numbers, one source for every painter: `gpu/button_pictures.zig` draws
//! them natively, and the web page draws the same ones (`web/ui_frame.zig`
//! sends them). One unit is the height of the letters around it, so a picture
//! is as large as its line; its top is 0 and it is `height` tall.
//!
//! **A picture stretches with what is printed on it.** It is drawn at its
//! smallest width; when the letters need more, everything right of the middle
//! moves right by that much, and what is on the middle by half of it.
const std = @import("std");
const button_names = @import("../runtime/button_names.zig");

const Mark = button_names.Mark;
const Shape = button_names.Shape;

/// How tall every picture is, in letters.
pub const height: f32 = 1.2;
/// The room on either side of one, so two of them do not touch.
pub const margin: f32 = 0.07;

/// What a part is painted in.
pub const Tone = enum(u8) {
    /// The words' own colour.
    ink = 0,
    /// What stands out on it: near black on light words, near white on dark.
    paper = 1,
    /// The words' colour, half of it.
    faint = 2,
};

pub const Point = [2]f32;
/// The most points a shape or a line has.
pub const max_points = 5;

pub const Points = struct {
    items: [max_points]Point = @splat(.{ 0, 0 }),
    count: u8 = 0,

    fn of(points: []const Point) Points {
        var result: Points = .{ .count = @intCast(@min(points.len, max_points)) };
        @memcpy(result.items[0..result.count], points[0..result.count]);
        return result;
    }

    pub fn slice(self: *const Points) []const Point {
        return self.items[0..self.count];
    }
};

pub const Op = union(enum) {
    /// A filled box, its two upper corners and its two lower ones rounded.
    box: struct { from: Point, to: Point, upper: f32, lower: f32, tone: Tone },
    /// A filled shape without a dent.
    shape: struct { points: Points, tone: Tone },
    line: struct { points: Points, thickness: f32, closed: bool, tone: Tone },
    /// The letters, their middle here.
    letters: struct { at: Point, tone: Tone },

    pub fn tone(self: Op) Tone {
        return switch (self) {
            inline else => |part| part.tone,
        };
    }
};

/// The most parts a picture has.
pub const max_ops = 14;

/// One picture.
pub const Drawing = struct {
    /// Its smallest width.
    width: f32 = 1.08,
    /// How tall the letters on it are, and the room they keep on both sides
    /// together.
    letters: f32 = 0.7,
    room: f32 = 0.5,
    ops: [max_ops]Op = undefined,
    count: u8 = 0,

    /// Its parts, in the order they are painted.
    pub fn slice(self: *const Drawing) []const Op {
        return self.ops[0..self.count];
    }

    /// Whether any letters are painted on it.
    pub fn hasLetters(self: *const Drawing) bool {
        for (self.slice()) |op| if (op == .letters) return true;
        return false;
    }

    /// How much wider than `width` it has to be for letters `measured` wide at
    /// the size of the words around it.
    pub fn extra(self: *const Drawing, measured: f32) f32 {
        if (!(measured > 0)) return 0;
        return @max(0, measured * self.letters + self.room - self.width);
    }

    /// The room it takes in the line.
    pub fn advance(self: *const Drawing, measured: f32) f32 {
        return self.width + self.extra(measured) + margin * 2;
    }

    /// Where `x` is once the picture is `wider`.
    pub fn stretched(self: *const Drawing, x: f32, wider: f32) f32 {
        const middle = self.width / 2;
        if (@abs(x - middle) < 0.001) return x + wider / 2;
        return if (x > middle) x + wider else x;
    }

    fn add(self: *Drawing, op: Op) void {
        if (self.count == max_ops) return;
        self.ops[self.count] = op;
        self.count += 1;
    }

    fn box(self: *Drawing, left: f32, top: f32, right: f32, bottom: f32, radius: f32, tone: Tone) void {
        self.add(.{ .box = .{ .from = .{ left, top }, .to = .{ right, bottom }, .upper = radius, .lower = radius, .tone = tone } });
    }

    fn circle(self: *Drawing, x: f32, y: f32, radius: f32, tone: Tone) void {
        self.box(x - radius, y - radius, x + radius, y + radius, radius, tone);
    }

    fn line(self: *Drawing, points: []const Point, thickness: f32, closed: bool, tone: Tone) void {
        self.add(.{ .line = .{ .points = .of(points), .thickness = thickness, .closed = closed, .tone = tone } });
    }

    fn word(self: *Drawing, x: f32, y: f32, tone: Tone) void {
        self.add(.{ .letters = .{ .at = .{ x, y }, .tone = tone } });
    }

    /// An arrow head with its middle at (`x`, `y`), pointing as `mark` says;
    /// nothing for a mark that is no arrow.
    fn arrow(self: *Drawing, mark: Mark, x: f32, y: f32, size: f32, tone: Tone) void {
        const long = size * 0.5;
        const wide = size * 0.6;
        const points: [3]Point = switch (mark) {
            .up => .{ .{ x, y - long }, .{ x + wide, y + long }, .{ x - wide, y + long } },
            .down => .{ .{ x, y + long }, .{ x - wide, y - long }, .{ x + wide, y - long } },
            .left => .{ .{ x - long, y }, .{ x + long, y - wide }, .{ x + long, y + wide } },
            .right => .{ .{ x + long, y }, .{ x - long, y + wide }, .{ x - long, y - wide } },
            else => return,
        };
        self.add(.{ .shape = .{ .points = .of(&points), .tone = tone } });
    }

    /// A sign cut out of a button, its middle at (`x`, `y`).
    fn sign(self: *Drawing, mark: Mark, x: f32, y: f32) void {
        switch (mark) {
            .none => self.word(x, y, .paper),
            .up, .down, .left, .right => self.arrow(mark, x, y, 0.42, .paper),
            .cross => {
                self.line(&.{ .{ x - 0.2, y - 0.2 }, .{ x + 0.2, y + 0.2 } }, 0.11, false, .paper);
                self.line(&.{ .{ x + 0.2, y - 0.2 }, .{ x - 0.2, y + 0.2 } }, 0.11, false, .paper);
            },
            .circle => {
                self.circle(x, y, 0.28, .paper);
                self.circle(x, y, 0.17, .ink);
            },
            .square => {
                self.box(x - 0.25, y - 0.25, x + 0.25, y + 0.25, 0.04, .paper);
                self.box(x - 0.14, y - 0.14, x + 0.14, y + 0.14, 0, .ink);
            },
            .triangle => self.line(&.{ .{ x, y - 0.26 }, .{ x + 0.25, y + 0.16 }, .{ x - 0.25, y + 0.16 } }, 0.1, true, .paper),
            .lines => for ([_]f32{ -0.16, 0, 0.16 }) |down| {
                self.line(&.{ .{ x - 0.24, y + down }, .{ x + 0.24, y + down } }, 0.08, false, .paper);
            },
            .windows => {
                self.box(x - 0.28, y - 0.22, x + 0.1, y + 0.1, 0.04, .paper);
                self.box(x - 0.21, y - 0.15, x + 0.03, y + 0.03, 0, .ink);
                self.box(x - 0.13, y - 0.13, x + 0.31, y + 0.25, 0.04, .ink);
                self.box(x - 0.08, y - 0.08, x + 0.28, y + 0.22, 0.04, .paper);
                self.box(x - 0.01, y - 0.01, x + 0.21, y + 0.15, 0, .ink);
            },
            .plus => {
                self.line(&.{ .{ x - 0.22, y }, .{ x + 0.22, y } }, 0.1, false, .paper);
                self.line(&.{ .{ x, y - 0.22 }, .{ x, y + 0.22 } }, 0.1, false, .paper);
            },
            .minus => self.line(&.{ .{ x - 0.22, y }, .{ x + 0.22, y } }, 0.1, false, .paper),
            .share => {
                self.line(&.{ .{ x, y + 0.08 }, .{ x, y - 0.24 } }, 0.07, false, .paper);
                self.line(&.{ .{ x - 0.12, y - 0.13 }, .{ x, y - 0.26 }, .{ x + 0.12, y - 0.13 } }, 0.07, false, .paper);
                self.line(&.{ .{ x - 0.22, y - 0.02 }, .{ x - 0.22, y + 0.22 }, .{ x + 0.22, y + 0.22 }, .{ x + 0.22, y - 0.02 } }, 0.07, false, .paper);
            },
            .home => {
                self.add(.{ .shape = .{ .points = .of(&.{ .{ x, y - 0.27 }, .{ x + 0.27, y - 0.01 }, .{ x - 0.27, y - 0.01 } }), .tone = .paper } });
                self.box(x - 0.18, y - 0.03, x + 0.18, y + 0.24, 0.02, .paper);
                self.box(x - 0.05, y + 0.07, x + 0.05, y + 0.24, 0, .ink);
            },
            .left_button, .right_button, .middle_button, .wheel_up, .wheel_down, .wheel => {},
        }
    }
};

/// **The drawing of a button** and the sign on it; its letters have their
/// place where it has some.
pub fn of(shape: Shape, mark: Mark) Drawing {
    var it = drawn(shape, mark);
    // Letters nobody paints make no picture wider.
    if (!it.hasLetters()) it.letters = 0;
    return it;
}

/// Which way a mark points: across (right is 1) and down (down is 1).
fn wayOf(mark: Mark) Point {
    return switch (mark) {
        .up => .{ 0, -1 },
        .down => .{ 0, 1 },
        .left => .{ -1, 0 },
        .right => .{ 1, 0 },
        else => .{ 0, 0 },
    };
}

fn drawn(shape: Shape, mark: Mark) Drawing {
    var it: Drawing = .{};
    switch (shape) {
        // A cap on its base: the base shows under it, as on a keyboard seen
        // from the front.
        .key => {
            it.box(0, 0.14, 1.08, 1.16, 0.22, .faint);
            it.box(0, 0.04, 1.08, 1.04, 0.22, .ink);
            it.sign(mark, 0.54, 0.54);
        },
        .face => {
            it.letters = 0.74;
            it.room = 0.4;
            it.circle(0.54, 0.6, 0.54, .ink);
            it.sign(mark, 0.54, 0.6);
        },
        .small => {
            it.letters = 0.5;
            it.box(0, 0.19, 1.08, 1.01, 0.41, .ink);
            it.sign(mark, 0.54, 0.6);
        },
        .shoulder => {
            it.width = 1.4;
            it.letters = 0.68;
            it.add(.{ .box = .{ .from = .{ 0, 0.19 }, .to = .{ 1.4, 1.01 }, .upper = 0.4, .lower = 0.14, .tone = .ink } });
            it.sign(mark, 0.7, 0.61);
        },
        .trigger => {
            it.width = 1.3;
            it.letters = 0.66;
            it.add(.{ .box = .{ .from = .{ 0, 0.02 }, .to = .{ 1.3, 1.18 }, .upper = 0.64, .lower = 0.16, .tone = .ink } });
            it.sign(mark, 0.65, 0.7);
        },
        // The well, the cap with the stick's letter, and the way it is pushed:
        // all four small, or one large with the cap out of its way.
        .stick => {
            it.letters = 0.5;
            it.room = 0;
            it.circle(0.54, 0.6, 0.54, .faint);
            const across, const down = wayOf(mark);
            const aside = 0.11;
            it.circle(0.54 - across * aside, 0.6 - down * aside, 0.29, .ink);
            it.word(0.54 - across * aside, 0.6 - down * aside, .paper);
            if (mark == .none) {
                for ([_]Mark{ .up, .down, .left, .right }) |way| {
                    const to = wayOf(way);
                    it.arrow(way, 0.54 + to[0] * 0.42, 0.6 + to[1] * 0.42, 0.2, .ink);
                }
            } else it.arrow(mark, 0.54 + across * 0.36, 0.6 + down * 0.36, 0.3, .ink);
        },
        .click => {
            it.letters = 0.44;
            it.room = 0;
            it.circle(0.54, 0.6, 0.54, .faint);
            it.circle(0.54, 0.6, 0.42, .ink);
            it.word(0.54, 0.6, .paper);
        },
        // The cross, and the arm that is pressed lit, the others not.
        .dpad => {
            const across, const down = wayOf(mark);
            const rest: Tone = if (across == 0 and down == 0) .ink else .faint;
            // Three boxes that never lie on each other: two see-through ones
            // would show where they cross.
            it.box(0.35, 0.06, 0.73, 1.14, 0.09, rest);
            it.box(0, 0.41, 0.35, 0.79, 0.09, rest);
            it.box(0.73, 0.41, 1.08, 0.79, 0.09, rest);
            if (rest == .ink) return it;
            const middle: Point = .{ 0.54 + across * 0.36, 0.6 + down * 0.355 };
            const half: Point = if (across != 0) .{ 0.18, 0.19 } else .{ 0.19, 0.185 };
            it.box(middle[0] - half[0], middle[1] - half[1], middle[0] + half[0], middle[1] + half[1], 0.09, .ink);
            it.arrow(mark, middle[0], middle[1], 0.24, .paper);
        },
        // An outline, with the button that is pressed filled in.
        .mouse => {
            it.width = 0.84;
            it.box(0, 0, 0.84, 1.2, 0.42, .ink);
            it.box(0.07, 0.07, 0.77, 1.13, 0.35, .paper);
            const middle = 0.42;
            const wheel = mark == .wheel_up or mark == .wheel_down or mark == .wheel;
            if (!wheel) it.line(&.{ .{ 0.05, 0.57 }, .{ 0.79, 0.57 } }, 0.06, false, .ink);
            switch (mark) {
                .left_button => it.add(.{ .shape = .{ .points = .of(&.{ .{ middle - 0.03, 0.13 }, .{ middle - 0.03, 0.52 }, .{ 0.13, 0.52 }, .{ 0.13, 0.36 }, .{ 0.22, 0.2 } }), .tone = .ink } }),
                .right_button => it.add(.{ .shape = .{ .points = .of(&.{ .{ middle + 0.03, 0.52 }, .{ middle + 0.03, 0.13 }, .{ 0.62, 0.2 }, .{ 0.71, 0.36 }, .{ 0.71, 0.52 } }), .tone = .ink } }),
                .middle_button => it.box(middle - 0.08, 0.2, middle + 0.08, 0.5, 0.08, .ink),
                .wheel_up, .wheel_down => {
                    it.box(middle - 0.05, 0.42, middle + 0.05, 0.7, 0.05, .ink);
                    it.arrow(if (mark == .wheel_up) .up else .down, middle, if (mark == .wheel_up) 0.27 else 0.87, 0.2, .ink);
                },
                .wheel => {
                    it.box(middle - 0.05, 0.46, middle + 0.05, 0.74, 0.05, .ink);
                    it.arrow(.up, middle, 0.29, 0.18, .ink);
                    it.arrow(.down, middle, 0.91, 0.18, .ink);
                },
                else => {},
            }
        },
        // A ring with the word in it, as the button on the glass is.
        .touch => {
            it.letters = 0.62;
            it.room = 0.56;
            it.box(0, 0.06, 1.08, 1.14, 0.54, .ink);
            it.box(0.08, 0.14, 1, 1.06, 0.46, .paper);
            it.word(0.54, 0.6, .ink);
        },
        // Only the arrow, a dot when it points nowhere.
        .arrow => {
            it.width = 0.9;
            it.arrow(mark, 0.45, 0.6, 0.7, .ink);
            if (it.count == 0) it.circle(0.45, 0.6, 0.2, .ink);
        },
    }
    return it;
}

test {
    _ = @import("button_picture_tests.zig");
}
