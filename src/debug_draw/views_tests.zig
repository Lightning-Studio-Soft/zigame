//! The views' names, colours and words, on numbers made up for each case
//! (docs/RENDERING.md → "Views of what a picture costs"). The numbers of a
//! real picture are in `gpu/frame_views_tests.zig`.
const std = @import("std");
const views = @import("views.zig");

const testing = std.testing;
const View = views.View;
const Seen = views.Seen;

/// A picture of 1,000 pixels: `parts` are a number and how many pixels have it.
fn picture(view: View, parts: []const struct { f32, usize }) Seen {
    var seen: Seen = .{ .view = view };
    for (parts) |part| {
        for (0..part[1]) |_| seen.count(part[0]);
    }
    seen.empty = 1000 - seen.drawn();
    return seen;
}

fn expectSays(says: []const u8, next: []const u8, seen: Seen) !void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try seen.writeSays(&writer);
    try testing.expectEqualStrings(says, writer.buffered());
    try testing.expectEqualStrings(next, seen.next());
}

test "views: a view is asked for by its name, and there is no other" {
    try testing.expectEqual(View.overdraw, View.parse("Overdraw").?);
    try testing.expectEqual(View.none, View.parse("none").?);
    try testing.expectEqual(null, View.parse("wireframe"));
    try testing.expectEqualStrings("none, overdraw, lights, detail, shadows, textures, hidden", views.names);
    for (std.enums.values(View)) |view| {
        try testing.expect((std.mem.findScalar(View, &View.all, view) != null) == (view != .none));
    }
}

test "views: the steps of a view stand in order, fit the shader's table and are each told apart" {
    for (View.all) |view| {
        const steps = view.steps();
        try testing.expect(steps.len >= 2 and steps.len <= views.most_steps);
        for (steps, 0..) |step, index| {
            try testing.expectEqual(index, view.stepOf(step.from));
            for (steps[index + 1 ..]) |later| {
                try testing.expect(later.from > step.from);
                try testing.expect(!std.mem.eql(u8, &later.color, &step.color));
                try testing.expect(!std.mem.eql(u8, later.named, step.named));
            }
        }
        // Whatever is under the first step is still in it.
        try testing.expectEqual(0, view.stepOf(-1));
        try testing.expectEqual(steps.len - 1, view.stepOf(60_000));
    }
    // A detail level's number is its own step.
    for (std.enums.values(views.Detail)) |level| {
        try testing.expectEqual(@as(usize, @backingInt(level)), View.detail.stepOf(@floatFromInt(@backingInt(level))));
    }
    try testing.expectEqual(views.Detail.finest, views.Detail.at(0));
    try testing.expectEqual(views.Detail.further, views.Detail.at(5));
}

test "views: overdraw says how often a pixel is drawn, and what to do where it is too often" {
    try expectSays("What is drawn is drawn 1.5 times.", "", picture(.overdraw, &.{ .{ 1, 500 }, .{ 2, 500 } }));
    try expectSays(
        "What is drawn is drawn 5.0 times, and 20% of it ten times or more.",
        views.advice.overdraw,
        picture(.overdraw, &.{ .{ 1.25, 800 }, .{ 20, 200 } }),
    );
    // Often everywhere, without one place that stands out.
    try expectSays("What is drawn is drawn 6.0 times.", views.advice.overdraw, picture(.overdraw, &.{.{ 6, 1000 }}));
    // A spark is no reason to change anything.
    try expectSays("What is drawn is drawn 1.1 times, and 1% of it ten times or more.", "", picture(.overdraw, &.{ .{ 1, 990 }, .{ 12, 10 } }));
}

test "views: the sky is nothing drawn, and an empty picture says so" {
    var seen = picture(.overdraw, &.{.{ 3, 100 }});
    try testing.expectEqual(900, seen.empty);
    try expectSays("What is drawn is drawn 3.0 times.", "", seen);
    try expectSays("Nothing is drawn in this picture.", "", picture(.textures, &.{}));
    try expectSays("No mesh is drawn in this picture.", "", picture(.hidden, &.{}));
    seen = .{};
    try expectSays("", "", seen);
}

test "views: a share is of what is drawn, never of a picture that is mostly sky" {
    // A tenth of the picture has anything in it, and most of that is red.
    for ([_]View{ .overdraw, .lights, .detail, .shadows, .textures, .textures }, [_]f32{ 12, 8, 1, 5_000_000, 5, 0.1 }) |view, value| {
        const seen = picture(view, &.{ .{ value, 86 }, .{ if (view == .detail) 2 else 1, 14 } });
        try testing.expectEqual(900, seen.empty);
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try seen.writeSays(&writer);
        errdefer std.debug.print("{t}: {s}\n", .{ view, writer.buffered() });
        try testing.expect(std.mem.indexOf(u8, writer.buffered(), if (view == .overdraw) "86% of it" else "86% of what is drawn") != null);
        try testing.expect(std.mem.indexOf(u8, writer.buffered(), "% of the picture") == null);
    }
}

test "views: lights says how many reach a pixel" {
    try expectSays("2.0 lights reach a pixel.", "", picture(.lights, &.{.{ 2, 1000 }}));
    try expectSays(
        "5.0 lights reach a pixel, and six or more reach 50% of what is drawn.",
        views.advice.lights,
        picture(.lights, &.{ .{ 2, 500 }, .{ 8, 500 } }),
    );
}

test "views: detail says which part of the picture is a dense model without levels" {
    const Detail = views.Detail;
    const number = struct {
        fn of(level: Detail) f32 {
            return @floatFromInt(@backingInt(level));
        }
    }.of;
    try expectSays(
        "Dense models with no detail levels cover 30% of what is drawn.",
        views.advice.detail,
        picture(.detail, &.{ .{ number(.none), 400 }, .{ number(.none_and_dense), 300 }, .{ number(.finest), 300 } }),
    );
    try expectSays(
        "Models with every triangle they have cover 25% of what is drawn: they are near enough to show them.",
        "",
        picture(.detail, &.{ .{ number(.finest), 250 }, .{ number(.card), 750 } }),
    );
    try expectSays("No model in the picture has more triangles than it can show.", "", picture(.detail, &.{ .{ number(.none), 10 }, .{ number(.third), 10 } }));
}

test "views: shadows says how much of the picture is dear in them" {
    try expectSays("No mesh in the picture is dear in the shadows.", "", picture(.shadows, &.{ .{ 0, 500 }, .{ 400, 500 } }));
    try expectSays(
        "Meshes that add 2 million triangles of shadow a frame or more cover 10% of what is drawn.",
        views.advice.shadows,
        picture(.shadows, &.{ .{ 0.3, 900 }, .{ 48_000, 100 } }),
    );
    var still = picture(.shadows, &.{.{ 0, 1000 }});
    still.shadows_kept = true;
    try expectSays("No shadow is drawn again for this picture: nothing that casts one moves, and the shadow maps are kept.", "", still);
}

test "views: textures says which is finer than the picture shows, or too small for it" {
    try expectSays("Every texture in the picture is about as fine as it can show.", "", picture(.textures, &.{ .{ 0, 400 }, .{ 1.2, 600 } }));
    try expectSays(
        "Textures at least four times finer than the picture shows cover 40% of what is drawn.",
        views.advice.too_fine,
        picture(.textures, &.{ .{ 1, 500 }, .{ 7.6, 400 }, .{ 0.2, 100 } }),
    );
    try expectSays(
        "Textures too small for where they are seen from cover 60% of what is drawn: it is blurred there.",
        views.advice.too_coarse,
        picture(.textures, &.{ .{ 0.1, 600 }, .{ 9, 400 } }),
    );
    // The budget comes first, though much of it is only soft by that.
    var short = picture(.textures, &.{ .{ 0.1, 100 }, .{ 0.7, 400 }, .{ 1.5, 300 }, .{ 9, 200 } });
    try expectSays("Textures at least four times finer than the picture shows cover 20% of what is drawn.", views.advice.too_fine, short);
    short.no_room = true;
    try expectSays("The textures' budget has no room for all this picture shows: 50% of what is drawn is soft or blurred.", views.advice.no_room, short);
    // Not all of it: a picture that is small in its file is blue with any budget.
    try testing.expectStringStartsWith(views.advice.no_room, "Some of what is blue ");
    // Where nothing on the screen lacks for it, it is no matter.
    short = picture(.textures, &.{ .{ 1.5, 700 }, .{ 9, 300 } });
    short.no_room = true;
    try expectSays("Textures at least four times finer than the picture shows cover 30% of what is drawn.", views.advice.too_fine, short);
    short = picture(.textures, &.{ .{ 0.7, 20 }, .{ 1.5, 980 } });
    short.no_room = true;
    try expectSays("The textures' budget has no room for all this picture shows: 2% of what is drawn is soft or blurred.", "", short);
    // A little of either is told, and nothing has to be done.
    try expectSays("Textures too small for where they are seen from cover 2% of what is drawn: it is blurred there.", "", picture(.textures, &.{ .{ 0.1, 20 }, .{ 1, 980 } }));
}

test "views: hidden says what was left out, or that nothing here can hide anything" {
    var seen = picture(.hidden, &.{.{ 0, 1000 }});
    try expectSays("Nothing hides another thing here: no Occluder is in view.", views.advice.hidden, seen);
    seen.can_hide = true;
    try expectSays("The Occluders in view hide nothing here.", "", seen);
    seen.hidden = 1;
    try expectSays("1 thing is hidden and not drawn: the orange box.", "", seen);
    seen.hidden = 55;
    try expectSays("55 things are hidden and not drawn: the orange boxes.", "", seen);
    seen.hidden_of_crowd = 1200;
    try expectSays("55 things are hidden and not drawn: the orange boxes. 1200 of a crowd are hidden too, without a box.", "", seen);
    seen.hidden = 0;
    seen.hidden_of_crowd = 1;
    try expectSays("1 of a crowd is hidden too, without a box.", "", seen);
}

test "views: a share is told so that a little is not nothing" {
    for ([_]struct { f64, []const u8 }{
        .{ 0, "none" },
        .{ 0.0004, "under 0.1%" },
        .{ 0.004, "0.4%" },
        .{ 0.05, "5%" },
        .{ 0.996, "over 99%" },
        .{ 1, "all" },
    }) |case| {
        var buffer: [32]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buffer, "{f}", .{views.percent(case[0])}));
    }
}

test "views: each says what it shows in a sentence, and knows every advice its pictures can lead to" {
    try testing.expectEqual(0, View.none.advices(false).len);
    for (View.all) |view| {
        try testing.expect(std.mem.startsWith(u8, view.shows(), "Shows ") and std.mem.endsWith(u8, view.shows(), "."));
        for (view.steps()) |step| for ([_]bool{ false, true }) |no_room| {
            try testing.expect(view.advices(no_room).len > 0);
            var seen = picture(view, &.{.{ step.from, 1000 }});
            seen.no_room = no_room;
            const next = seen.next();
            if (next.len == 0) continue;
            for (view.advices(no_room)) |advice| {
                if (std.mem.eql(u8, advice, next)) break;
            } else {
                std.debug.print("the {t} view's page does not have: {s}\n", .{ view, next });
                return error.NotOnThePage;
            }
        };
    }
}

test "views: for a terminal, what it says, what to do, and each colour in the picture, the commonest first" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try picture(.overdraw, &.{ .{ 1, 300 }, .{ 2, 499 }, .{ 7, 1 }, .{ 20, 200 } }).writeText(&writer);
    try testing.expectEqualStrings(
        "What is drawn is drawn 5.3 times, and 20% of it ten times or more.\n" ++
            "Next: " ++ views.advice.overdraw ++ "\n" ++
            "\n" ++
            "  light blue  50%        twice\n" ++
            "  dark blue   30%        drawn once\n" ++
            "  red         20%        ten times or more\n" ++
            "  orange      0.1%       six to nine times\n",
        writer.buffered(),
    );
    // With nothing to do, no such line.
    writer = .fixed(&buffer);
    try picture(.lights, &.{.{ 2, 1000 }}).writeText(&writer);
    try testing.expectEqualStrings("2.0 lights reach a pixel.\n\n  light blue  all        two\n", writer.buffered());
}

test "views: an answer to a tool has the same, as fields" {
    var buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    try json.beginObject();
    try picture(.shadows, &.{ .{ 0.3, 667 }, .{ 48_000, 333 } }).writeFields(&json);
    try json.endObject();
    try testing.expectEqualStrings(
        "{\"view\":\"shadows\"," ++
            "\"says\":\"Meshes that add 2 million triangles of shadow a frame or more cover 33% of what is drawn.\"," ++
            "\"next\":\"" ++ views.advice.shadows ++ "\"," ++
            "\"colors\":[" ++
            "{\"color\":\"dark blue\",\"is\":\"under 10,000 triangles of shadow a frame\",\"percent\":66.7}," ++
            "{\"color\":\"red\",\"is\":\"10 million or more\",\"percent\":33.3}]}",
        writer.buffered(),
    );
}
