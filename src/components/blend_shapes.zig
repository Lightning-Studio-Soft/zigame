//! **BlendShapes** — the shapes a character wears (blend shapes, morph targets),
//! as many as a script likes to drive (docs/RENDERING.md → "Animation" → "Morph
//! targets").
//!
//! Each row is a **shape** by the name the model gives it and how much of it
//! shows. Every part of the model that has a shape of that name wears it, so one
//! row closes a face's eye and moves its lashes. A shape that the file left
//! without a name is worn by its number, counted from 0 in each part (`"130"`); a
//! model that names one so means that one.
//!
//! They come on top of what the clips, the file and a `Morph` wear; with `replace`
//! they are all there is. A `Morph` is enough for a handful: it is a fraction of
//! this one's size. A script sets the rows with `zigame.animation.set_shape` and
//! `set_shapes`, an agent with the `blend_shapes` tool.
//!
//! **The rows stand in the order of their names**, whatever order a script set
//! them in, and a shape worn by 0 has none: two machines that wear the same hold
//! the same.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

/// One field of the component, as the registry describes it.
pub const FieldDescriptor = component_meta.FieldDescriptor;
/// The shapes table, as the registry describes it.
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Most shapes one character wears at a time. Its model may have any number.
pub const max_shapes: usize = 255;
/// Most bytes of a shape's name.
pub const max_name: usize = 55;

/// Why a shape can't be worn.
pub const SetError = error{
    /// As many are worn as there is room for.
    TooManyShapes,
    /// The model calls it by a longer name than a row holds.
    NameTooLong,
    /// The weight is no number.
    NotANumber,
};

/// `err` in words, for whoever asked.
pub fn whyNot(err: SetError) []const u8 {
    return switch (err) {
        error.TooManyShapes => std.fmt.comptimePrint("a character wears at most {d} shapes at a time: set one it no longer needs to 0", .{max_shapes}),
        error.NameTooLong => std.fmt.comptimePrint("a shape whose name is longer than {d} letters can't be worn by name: say its number, or give it a shorter one in the model", .{max_name}),
        error.NotANumber => "a shape's weight must be a number",
    };
}

/// One shape and how much of it is worn.
pub const WornShape = struct {
    /// The shape's name in the model, or its number.
    shape: [max_name + 1]u8 = @splat(0),
    shape_len: u8 = 0,
    /// 0 is nothing of it, 1 all; less than 0 and more than 1 go on past it.
    weight: f32 = 1,

    /// The shape's name.
    pub fn getShape(self: *const WornShape) []const u8 {
        return self.shape[0..@min(self.shape_len, max_name)];
    }

    /// Set the shape's name (cut to fit 55 bytes).
    pub fn setShape(self: *WornShape, text: []const u8) void {
        const length = @min(text.len, max_name);
        @memcpy(self.shape[0..length], text[0..length]);
        @memset(self.shape[length..], 0);
        self.shape_len = @intCast(length);
    }

    /// The number it says, when it is one: a target without a name.
    pub fn number(self: *const WornShape) ?u32 {
        return numberOf(self.getShape());
    }

    fn before(_: void, first: WornShape, second: WornShape) bool {
        return std.mem.order(u8, first.getShape(), second.getShape()) == .lt;
    }
};

/// The number `text` says, when it is nothing but one.
pub fn numberOf(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    for (text) |letter| if (!std.ascii.isDigit(letter)) return null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

/// The component: up to 255 shapes worn at a time.
pub const BlendShapes = struct {
    shapes: [max_shapes]WornShape = @splat(.{}),
    shape_count: u8 = 0,
    /// Off: on top of what clips, the file and a `Morph` wear. On: these are all
    /// it wears.
    replace: bool = false,

    /// The rows in use.
    pub fn list(self: *const BlendShapes) []const WornShape {
        return self.shapes[0..@min(self.shape_count, max_shapes)];
    }

    /// How much of `shape` the rows wear: 0 for one they do not name.
    pub fn weight(self: *const BlendShapes, shape: []const u8) f32 {
        // A file may list them in any order, and the last to name one counts.
        var index = self.list().len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, self.shapes[index].getShape(), shape)) return self.shapes[index].weight;
        }
        return 0;
    }

    /// Wear `amount` of `shape`; 0 takes it off.
    pub fn set(self: *BlendShapes, shape: []const u8, amount: f32) SetError!void {
        self.tidy();
        return self.setTidy(shape, amount);
    }

    /// `set` on rows that `tidy` has put in order, one after another.
    pub fn setTidy(self: *BlendShapes, shape: []const u8, amount: f32) SetError!void {
        if (shape.len > max_name) return error.NameTooLong;
        if (!std.math.isFinite(amount)) return error.NotANumber;
        const count = self.list().len;
        const at = self.placeOf(shape);
        const there = at < count and std.mem.eql(u8, self.shapes[at].getShape(), shape);
        if (there and amount != 0) {
            self.shapes[at].weight = amount;
        } else if (there) {
            std.mem.copyForwards(WornShape, self.shapes[at .. count - 1], self.shapes[at + 1 .. count]);
            self.shapes[count - 1] = .{};
            self.shape_count = @intCast(count - 1);
        } else if (amount != 0) {
            if (count == max_shapes) return error.TooManyShapes;
            std.mem.copyBackwards(WornShape, self.shapes[at + 1 .. count + 1], self.shapes[at..count]);
            self.shapes[at] = .{ .weight = amount };
            self.shapes[at].setShape(shape);
            self.shape_count = @intCast(count + 1);
        }
    }

    /// Take every shape off.
    pub fn clear(self: *BlendShapes) void {
        for (self.shapes[0..self.list().len]) |*row| row.* = .{};
        self.shape_count = 0;
    }

    /// Put the rows in the order of their names, each name once: of two the later
    /// one stays.
    pub fn tidy(self: *BlendShapes) void {
        const rows_in_use = self.shapes[0..self.list().len];
        if (isTidy(rows_in_use)) return;
        std.mem.sort(WornShape, rows_in_use, {}, WornShape.before);
        var kept: usize = 0;
        for (rows_in_use, 0..) |row, index| {
            if (index + 1 < rows_in_use.len and std.mem.eql(u8, row.getShape(), rows_in_use[index + 1].getShape())) continue;
            rows_in_use[kept] = row;
            kept += 1;
        }
        for (rows_in_use[kept..]) |*row| row.* = .{};
        self.shape_count = @intCast(kept);
    }

    /// Whether each row's name comes after the one before it. Asked at every shape
    /// that is set by itself, so it looks at each name once.
    fn isTidy(rows_in_use: []const WornShape) bool {
        if (rows_in_use.len < 2) return true;
        for (rows_in_use[0 .. rows_in_use.len - 1], rows_in_use[1..]) |*row, *next| {
            if (std.mem.order(u8, row.getShape(), next.getShape()) != .lt) return false;
        }
        return true;
    }

    /// Where `shape` is, or would go, among rows in order.
    fn placeOf(self: *const BlendShapes, shape: []const u8) usize {
        return std.sort.lowerBound(WornShape, self.list(), shape, order);
    }

    fn order(wanted: []const u8, row: WornShape) std.math.Order {
        return std.mem.order(u8, wanted, row.getShape());
    }
};

const shape_fields = [_]FieldDescriptor{
    .{ .name = "shape", .display_name = "Shape", .field_type = .string, .len_field = "shape_len", .tooltip = "The shape's name in the model; for one without a name its number, counted from 0." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .float, .speed = 0.01, .sent_step = 1.0 / 1024.0, .tooltip = "How much of it is worn: 0 nothing, 1 all of it." },
};

/// The `shapes` table's descriptor.
pub const rows = [_]RowsDescriptor{
    .{
        .name = "shapes",
        .display_name = "Shapes",
        .row_name = "Shape",
        .count_field = "shape_count",
        .fields = &shape_fields,
        .tooltip = "The shapes that are worn: up to 255 at a time. Every part of the model that has one of the name wears it.",
    },
};

/// The component's own fields, the shapes table aside.
pub const fields = [_]FieldDescriptor{
    .{ .name = "replace", .display_name = "Replace", .field_type = .bool, .omit_default = true, .tooltip = "Off: on top of what the clips, the file and a Morph wear. On: these are all it wears." },
};

/// What the registry knows of `BlendShapes`.
pub const meta = component_meta.describeWithRows(BlendShapes, .{
    .name = "BlendShapes",
    .category = "Animation",
    .description = "The shapes (blend shapes, morph targets) a character wears by name, as many as a script drives: a whole face.",
    .also = "morph target expression face viseme corrective",
}, &fields, &rows);

comptime {
    // Every character that has one carries it through each snapshot.
    std.debug.assert(@sizeOf(WornShape) == 64);
}

test {
    _ = @import("blend_shapes_tests.zig");
}
