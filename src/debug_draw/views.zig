//! **The views of what a picture costs** (docs/RENDERING.md → "Views of what
//! a picture costs"): the game's own picture in the colours of one question:
//! how often each pixel is drawn, how many lights reach it, which detail level
//! it is, what its shadow costs, how fine its texture is, what was hidden.
//!
//! This file is the one source of their names, their colours and their words.
//! The pass that draws them (`gpu/frame_views.zig`), the editor's page,
//! `zigame screenshot --view`, the tools and the docs all read it.
//!
//! Pure and allocation-free: `ops/api.zig` reaches it, which is in the
//! browser-clean tier (docs/WEB.md), so it imports nothing but `std`.
const std = @import("std");

/// The most colours a view has.
pub const most_steps = 8;

/// The display colour where nothing was drawn.
pub const empty_color = [3]u8{ 14, 16, 22 };

/// One colour of a view.
pub const Step = struct {
    /// The number it starts at; it ends where the next one starts.
    from: f32,
    color: [3]u8,
    /// What a person calls that colour.
    named: []const u8,
    /// What a pixel of it is.
    says: []const u8,
};

const grey = [3]u8{ 118, 122, 132 };
const dark_blue = [3]u8{ 40, 76, 180 };
const light_blue = [3]u8{ 72, 172, 230 };
const green = [3]u8{ 70, 186, 98 };
const yellow = [3]u8{ 240, 212, 64 };
const orange = [3]u8{ 242, 140, 40 };
const red = [3]u8{ 226, 48, 48 };
const violet = [3]u8{ 164, 104, 226 };

pub const View = enum {
    /// No view: the picture as a player sees it.
    none,
    overdraw,
    lights,
    detail,
    shadows,
    textures,
    hidden,

    /// Every view there is.
    pub const all = [_]View{ .overdraw, .lights, .detail, .shadows, .textures, .hidden };

    /// What the panel's row says.
    pub fn label(self: View) []const u8 {
        return switch (self) {
            .none => "The game",
            .overdraw => "Overdraw",
            .lights => "Lights",
            .detail => "Detail levels",
            .shadows => "Shadow cost",
            .textures => "Texture density",
            .hidden => "Hidden things",
        };
    }

    /// What it shows, for the panel, the tools and the docs alike.
    pub fn description(self: View) []const u8 {
        return switch (self) {
            .none => "the picture as a player sees it",
            .overdraw => "how many times each pixel is drawn: meshes, sprites and particles over one another",
            .lights => "how many lights reach each pixel",
            .detail => "which detail level each model is drawn at, and which dense models have none",
            .shadows => "how many triangles each mesh, with all its copies, adds to the shadow maps this frame draws; what stands still is kept in them and adds none",
            .textures => "how many texels of its base colour picture lie under each pixel, along one side",
            .hidden => "the boxes of what stands behind an Occluder and is not drawn (what the graphics card leaves out by itself has none)",
        };
    }

    /// The same as a sentence of its own.
    pub fn shows(self: View) []const u8 {
        return switch (self) {
            inline else => |tag| "Shows " ++ comptime tag.description() ++ ".",
        };
    }

    /// What its colours can lead to, whatever the picture has of them. While
    /// the textures' budget has `no_room`, a larger picture would not show.
    pub fn advices(self: View, no_room: bool) []const []const u8 {
        return switch (self) {
            .none => &.{},
            .overdraw => &.{advice.overdraw},
            .lights => &.{advice.lights},
            .detail => &.{advice.detail},
            .shadows => &.{advice.shadows},
            .textures => if (no_room) &.{ advice.too_fine, advice.no_room } else &.{ advice.too_fine, advice.too_coarse },
            .hidden => &.{advice.hidden},
        };
    }

    /// Its colours, by the number they start at.
    pub fn steps(self: View) []const Step {
        return switch (self) {
            .none => &.{},
            .overdraw => &overdraw_steps,
            .lights => &light_steps,
            .detail => &detail_steps,
            .shadows => &shadow_steps,
            .textures => &texture_steps,
            .hidden => &hidden_steps,
        };
    }

    /// The step `number` is in.
    pub fn stepOf(self: View, number: f32) usize {
        const all_steps = self.steps();
        var at: usize = 0;
        while (at + 1 < all_steps.len and number >= all_steps[at + 1].from) at += 1;
        return at;
    }

    /// A view by its name, however it is capitalised; null for no view of
    /// that name.
    pub fn parse(text: []const u8) ?View {
        for (std.enums.values(View)) |view| if (std.ascii.eqlIgnoreCase(text, @tagName(view))) return view;
        return null;
    }
};

/// "none, overdraw, …", for the doors' own words.
pub const names = blk: {
    var text: []const u8 = @tagName(View.none);
    for (View.all) |view| text = text ++ ", " ++ @tagName(view);
    break :blk text;
};

const overdraw_steps = [_]Step{
    .{ .from = 1, .color = dark_blue, .named = "dark blue", .says = "drawn once" },
    .{ .from = 1.5, .color = light_blue, .named = "light blue", .says = "twice" },
    .{ .from = 2.5, .color = green, .named = "green", .says = "three times" },
    .{ .from = 3.5, .color = yellow, .named = "yellow", .says = "four or five times" },
    .{ .from = 5.5, .color = orange, .named = "orange", .says = "six to nine times" },
    .{ .from = 9.5, .color = red, .named = "red", .says = "ten times or more" },
};

const light_steps = [_]Step{
    .{ .from = 0, .color = grey, .named = "grey", .says = "no light" },
    .{ .from = 0.5, .color = dark_blue, .named = "dark blue", .says = "one light" },
    .{ .from = 1.5, .color = light_blue, .named = "light blue", .says = "two" },
    .{ .from = 2.5, .color = green, .named = "green", .says = "three" },
    .{ .from = 3.5, .color = yellow, .named = "yellow", .says = "four or five" },
    .{ .from = 5.5, .color = orange, .named = "orange", .says = "six to nine" },
    .{ .from = 9.5, .color = red, .named = "red", .says = "ten or more" },
};

/// The number is the step itself: `Detail`.
const detail_steps = [_]Step{
    .{ .from = 0, .color = grey, .named = "grey", .says = "no detail levels, and no need of any" },
    .{ .from = 0.5, .color = red, .named = "red", .says = "no detail levels, and 5,000 triangles or more" },
    .{ .from = 1.5, .color = yellow, .named = "yellow", .says = "every triangle it has" },
    .{ .from = 2.5, .color = green, .named = "green", .says = "its second level" },
    .{ .from = 3.5, .color = light_blue, .named = "light blue", .says = "its third level" },
    .{ .from = 4.5, .color = dark_blue, .named = "dark blue", .says = "its fourth level, or a further one" },
    .{ .from = 5.5, .color = violet, .named = "violet", .says = "a picture of it on a card" },
};

/// What `View.detail` puts in a pixel.
pub const Detail = enum(u8) {
    none = 0,
    none_and_dense = 1,
    finest = 2,
    second = 3,
    third = 4,
    further = 5,
    card = 6,

    /// A model with no detail levels and this many triangles should have some.
    pub const dense_triangles = 5000;

    /// The level `level` (0 the finest) of a model that has some.
    pub fn at(level: usize) Detail {
        return switch (level) {
            0 => .finest,
            1 => .second,
            2 => .third,
            else => .further,
        };
    }
};

/// The number is thousands of triangles.
const shadow_steps = [_]Step{
    .{ .from = 0, .color = grey, .named = "grey", .says = "no shadow" },
    .{ .from = 0.0001, .color = dark_blue, .named = "dark blue", .says = "under 10,000 triangles of shadow a frame" },
    .{ .from = 10, .color = light_blue, .named = "light blue", .says = "10,000 to 100,000" },
    .{ .from = 100, .color = green, .named = "green", .says = "100,000 to 500,000" },
    .{ .from = 500, .color = yellow, .named = "yellow", .says = "500,000 to 2 million" },
    .{ .from = 2_000, .color = orange, .named = "orange", .says = "2 to 10 million" },
    .{ .from = 10_000, .color = red, .named = "red", .says = "10 million or more" },
};

const texture_steps = [_]Step{
    .{ .from = 0, .color = grey, .named = "grey", .says = "no picture on it" },
    .{ .from = 0.001, .color = dark_blue, .named = "dark blue", .says = "blurred: a texel is two pixels wide or more" },
    .{ .from = 0.5, .color = light_blue, .named = "light blue", .says = "soft: a texel is one to two pixels wide" },
    .{ .from = 1, .color = green, .named = "green", .says = "sharp: one to two texels to a pixel" },
    .{ .from = 2, .color = yellow, .named = "yellow", .says = "two to four texels to a pixel" },
    .{ .from = 4, .color = orange, .named = "orange", .says = "four to eight" },
    .{ .from = 8, .color = red, .named = "red", .says = "eight or more: at an eighth of its size it would look the same from here" },
};

const hidden_steps = [_]Step{
    .{ .from = 0, .color = grey, .named = "grey", .says = "drawn" },
    // The boxes are drawn over the picture: no pixel is counted here.
    .{ .from = 1, .color = orange, .named = "orange", .says = "the box of what is hidden, and not drawn" },
};

/// The boxes of `View.hidden`, over the picture.
pub const hidden_box_color = orange;

/// **What a drawn view says**: how many pixels have each colour.
pub const Seen = struct {
    view: View = .none,
    /// Pixels of each of `view.steps()`.
    pixels: [most_steps]u64 = @splat(0),
    /// Pixels nothing was drawn on: the sky, the background.
    empty: u64 = 0,
    /// Every drawn pixel's number, added up.
    sum: f64 = 0,
    /// Of `hidden`: how many things were not drawn, how many more of a crowd
    /// (which have no box), and whether anything in the scene can hide another.
    hidden: u32 = 0,
    hidden_of_crowd: u32 = 0,
    can_hide: bool = false,
    /// Of `textures`: their budget has no room for all this picture shows.
    no_room: bool = false,
    /// Of `shadows`: the maps are kept, and only what changed in them is drawn.
    shadows_kept: bool = false,

    /// Count one pixel something was drawn on.
    pub fn count(self: *Seen, number: f32) void {
        self.pixels[self.view.stepOf(number)] += 1;
        self.sum += number;
    }

    pub fn drawn(self: *const Seen) u64 {
        var total: u64 = 0;
        for (self.pixels) |pixels| total += pixels;
        return total;
    }

    /// Of the pixels something was drawn on, the share in the steps from
    /// `first` on.
    pub fn shareFrom(self: *const Seen, first: usize) f64 {
        var some: u64 = 0;
        for (self.pixels[@min(first, most_steps)..]) |pixels| some += pixels;
        return ratio(some, self.drawn());
    }

    /// The share of one step.
    pub fn shareOf(self: *const Seen, step: usize) f64 {
        return ratio(self.pixels[step], self.drawn());
    }

    /// The mean number of the pixels something was drawn on.
    pub fn mean(self: *const Seen) f64 {
        return self.sum / @as(f64, @floatFromInt(@max(self.drawn(), 1)));
    }

    /// What the picture says, in one or two sentences.
    pub fn writeSays(self: *const Seen, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.view == .none) return;
        if (self.drawn() == 0) return writer.writeAll(switch (self.view) {
            .overdraw, .textures => "Nothing is drawn in this picture.",
            else => "No mesh is drawn in this picture.",
        });
        const last = self.view.steps().len - 1;
        switch (self.view) {
            .none => {},
            .overdraw => {
                try writer.print("What is drawn is drawn {d:.1} times", .{self.mean()});
                const often = self.shareFrom(last);
                if (often > 0) try writer.print(", and {f} of it ten times or more", .{percent(often)});
                try writer.writeAll(".");
            },
            .lights => {
                try writer.print("{d:.1} lights reach a pixel", .{self.mean()});
                const many = self.shareFrom(last - 1);
                if (many > 0) try writer.print(", and six or more reach {f} of what is drawn", .{percent(many)});
                try writer.writeAll(".");
            },
            .detail => {
                const dense = self.shareOf(@backingInt(Detail.none_and_dense));
                if (dense > 0) return writer.print("Dense models with no detail levels cover {f} of what is drawn.", .{percent(dense)});
                const finest = self.shareOf(@backingInt(Detail.finest));
                if (finest > 0) return writer.print("Models with every triangle they have cover {f} of what is drawn: they are near enough to show them.", .{percent(finest)});
                try writer.writeAll("No model in the picture has more triangles than it can show.");
            },
            .shadows => {
                const dear = self.shareFrom(last - 1);
                if (dear > 0) return writer.print("Meshes that add 2 million triangles of shadow a frame or more cover {f} of what is drawn.", .{percent(dear)});
                if (self.shadows_kept and self.sum == 0) return writer.writeAll("No shadow is drawn again for this picture: nothing that casts one moves, and the shadow maps are kept.");
                try writer.writeAll("No mesh in the picture is dear in the shadows.");
            },
            .textures => {
                const waste = self.shareFrom(last - 1);
                const blurred = self.shareOf(1);
                if (self.lacks() > 0) return writer.print("The textures' budget has no room for all this picture shows: {f} of what is drawn is soft or blurred.", .{percent(self.lacks())});
                if (waste > 0 and waste >= blurred) return writer.print("Textures at least four times finer than the picture shows cover {f} of what is drawn.", .{percent(waste)});
                if (blurred > 0) return writer.print("Textures too small for where they are seen from cover {f} of what is drawn: it is blurred there.", .{percent(blurred)});
                try writer.writeAll("Every texture in the picture is about as fine as it can show.");
            },
            .hidden => {
                if (self.hidden == 0 and self.hidden_of_crowd == 0) return writer.writeAll(if (self.can_hide)
                    "The Occluders in view hide nothing here."
                else
                    "Nothing hides another thing here: no Occluder is in view.");
                if (self.hidden != 0) try writer.print("{d} {s} hidden and not drawn: the orange {s}.", .{ self.hidden, if (self.hidden == 1) "thing is" else "things are", if (self.hidden == 1) "box" else "boxes" });
                if (self.hidden != 0 and self.hidden_of_crowd != 0) try writer.writeAll(" ");
                if (self.hidden_of_crowd != 0) try writer.print("{d} of a crowd {s} hidden too, without a box.", .{ self.hidden_of_crowd, if (self.hidden_of_crowd == 1) "is" else "are" });
            },
        }
    }

    /// Of `textures`: the share that is soft or blurred while there is no room
    /// for more. What a budget takes first is one level, which is soft.
    fn lacks(self: *const Seen) f64 {
        return if (self.no_room) self.shareOf(1) + self.shareOf(2) else 0;
    }

    /// The colours in the picture, the commonest first.
    fn colors(self: *const Seen, buffer: *[most_steps]usize) []const usize {
        var len: usize = 0;
        for (self.view.steps(), 0..) |_, index| {
            if (self.pixels[index] == 0) continue;
            buffer[len] = index;
            len += 1;
        }
        std.mem.sort(usize, buffer[0..len], self, struct {
            fn more(seen: *const Seen, left: usize, right: usize) bool {
                return seen.pixels[left] > seen.pixels[right];
            }
        }.more);
        return buffer[0..len];
    }

    /// The whole of it for a terminal: what it says, the next step, and what
    /// each colour in the picture is.
    pub fn writeText(self: *const Seen, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.writeSays(writer);
        try writer.writeByte('\n');
        if (self.next().len != 0) try writer.print("Next: {s}\n", .{self.next()});
        try writer.writeByte('\n');
        var buffer: [most_steps]usize = undefined;
        for (self.colors(&buffer)) |index| {
            const step = &self.view.steps()[index];
            // `{f}` does not fill a column.
            var share_buffer: [16]u8 = undefined;
            var share: std.Io.Writer = .fixed(&share_buffer);
            try percent(self.shareOf(index)).format(&share);
            try writer.print("  {s: <11} {s: <10} {s}\n", .{ step.named, share.buffered(), step.says });
        }
    }

    /// The same as fields of the object being written: `view`, `says`, `next`
    /// when there is one, and `colors`.
    pub fn writeFields(self: *const Seen, json: *std.json.Stringify) std.json.Stringify.Error!void {
        var buffer: [512]u8 = undefined;
        var says: std.Io.Writer = .fixed(&buffer);
        self.writeSays(&says) catch {};
        try json.objectField("view");
        try json.write(@tagName(self.view));
        try json.objectField("says");
        try json.write(says.buffered());
        if (self.next().len != 0) {
            try json.objectField("next");
            try json.write(self.next());
        }
        try json.objectField("colors");
        try json.beginArray();
        var order: [most_steps]usize = undefined;
        for (self.colors(&order)) |index| {
            const step = &self.view.steps()[index];
            try json.beginObject();
            try json.objectField("color");
            try json.write(step.named);
            try json.objectField("is");
            try json.write(step.says);
            try json.objectField("percent");
            try json.write(@round(self.shareOf(index) * 1000) / 10);
            try json.endObject();
        }
        try json.endArray();
    }

    /// What to do about it. Empty: nothing.
    pub fn next(self: *const Seen) []const u8 {
        if (self.drawn() == 0) return "";
        const last = self.view.steps().len - 1;
        return switch (self.view) {
            .none => "",
            .overdraw => if (self.shareFrom(last) >= worth_a_step or self.mean() >= 4) advice.overdraw else "",
            .lights => if (self.shareFrom(last - 1) >= worth_a_step) advice.lights else "",
            .detail => if (self.shareOf(@backingInt(Detail.none_and_dense)) > 0) advice.detail else "",
            .shadows => if (self.shareFrom(last - 1) > 0) advice.shadows else "",
            .textures => if (self.lacks() > 0)
                (if (self.lacks() >= worth_a_step) advice.no_room else "")
            else if (self.shareFrom(last - 1) >= @max(worth_a_step, self.shareOf(1)))
                advice.too_fine
            else if (self.shareOf(1) >= worth_a_step)
                advice.too_coarse
            else
                "",
            .hidden => if (self.can_hide) "" else advice.hidden,
        };
    }
};

/// What each view can lead to. A name in backticks is a component, a field of
/// one, an import setting or a setting of project.json
/// (`views_advice_tests.zig` looks each up).
pub const advice = struct {
    pub const overdraw = "Where it is red, draw less over the same place: fewer or smaller particles, fewer see-through layers, or an `alpha_mode` of cutout in place of a see-through one.";
    pub const lights = "Where it is orange or red, give the lights a shorter `range`, or put fewer of them there.";
    pub const detail = "Give what is red its detail levels: `detail_levels` is off, in its import settings or on its `MeshRenderer`, or it has a `Lod` whose meshes are dense too.";
    pub const shadows = "On what is orange or red, turn `cast_shadows` off where its shadow is not missed, or have fewer lights cast one.";
    pub const too_fine = "Save the picture of what is orange or red at half its size, as long as that holds from as near as the player gets.";
    pub const too_coarse = "What is dark blue needs a larger picture, or the one it has repeated: `uv_scale` on its `Material`.";
    pub const no_room = "Some of what is blue has no room in the textures' budget: raise `rendering.textures.budget_mb` in project.json.";
    pub const hidden = "Put an `Occluder` on the walls and floors that stand in front of much.";
};

/// A share of the picture under this is no reason to change anything.
const worth_a_step = 0.05;

fn ratio(part: u64, whole: u64) f64 {
    return @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(@max(whole, 1)));
}

/// "12%", "0.3%", "all": what stands before "of the picture".
pub fn percent(share: f64) Percent {
    return .{ .share = share };
}

pub const Percent = struct {
    share: f64,

    pub fn format(self: Percent, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.share <= 0) return writer.writeAll("none");
        if (self.share >= 1) return writer.writeAll("all");
        const value = self.share * 100;
        if (value < 0.1) return writer.writeAll("under 0.1%");
        if (value > 99) return writer.writeAll("over 99%");
        if (value < 1) return writer.print("{d:.1}%", .{value});
        return writer.print("{d:.0}%", .{value});
    }
};

test {
    _ = @import("views_tests.zig");
    _ = @import("views_advice_tests.zig");
}
