//! **Who asks how much of the sun comes to a place** (docs/RENDERING.md -> "The
//! sun meets what throws the shadow"): the last lines of every lit shader.
//!
//! The pixels of a surface ask once, together, for the places they draw
//! (`sun_see`, shaders/sun_meets.wgsl). A decal and the contact shadows ask
//! alone, and so does a game's own shader for another place than it draws, as
//! water does for its bed. That is a second copy of all the rays, or a third,
//! and Direct3D 12's old compiler (FXC) takes most of its time for them even
//! where no pixel ever comes by. So a shader's text has them only if it asks,
//! and the hard edge's reads only as often as it needs them.
const std = @import("std");
const wgsl = @import("wgsl.zig");

/// Every pixel for itself and no other place, the hard sun's edge too: the engine's lit surfaces.
pub const own = "const SUN_ASKS_ELSEWHERE: bool = false;\nconst SUN_SEES_HARD: bool = true;\n" ++ @embedFile("../shaders/sun_own.wgsl");
/// The same, but a hard sun light by light, for a game's own shader says from which side of a leaf it asks.
pub const sides = "const SUN_ASKS_ELSEWHERE: bool = false;\nconst SUN_SEES_HARD: bool = false;\n" ++ @embedFile("../shaders/sun_sides.wgsl");
/// For the place that is drawn, but alone.
pub const alone = "const SUN_ASKS_ELSEWHERE: bool = false;\nconst SUN_SEES_HARD: bool = false;\n" ++ @embedFile("../shaders/sun_alone.wgsl");
/// Every pixel for itself, and a game's own shader for whatever place it likes.
pub const elsewhere = "const SUN_ASKS_ELSEWHERE: bool = true;\nconst SUN_SEES_HARD: bool = false;\n" ++ @embedFile("../shaders/sun_alone.wgsl");

/// What of the engine's asks the sun about a place that it is handed, and as
/// which argument. `sun_asks_tests.zig` holds this against the shaders.
pub const about_a_place = [_]struct { name: []const u8, argument: usize }{
    .{ .name = "light_shadow", .argument = 2 },
    .{ .name = "light_shadow_tent", .argument = 2 },
    .{ .name = "sample_sun_shadow", .argument = 0 },
    .{ .name = "sample_sun_shadow_tent", .argument = 0 },
    .{ .name = "sample_cascade", .argument = 1 },
};

/// What asks it for a `Surface`, which lies where the pixel does unless the file moves it.
pub const about_a_surface = [_][]const u8{ "pbr_lighting", "direct_light" };

/// What asks it for whatever it is handed: the engine's own parts of a lit
/// surface, which no file needs, and those that say where the pixel lies.
pub const about_anything = [_][]const u8{
    "shade",           "shade_lights", "shade_maps",     "shade_toon", "zg_weather",
    "sun_meets_again", "sun_see",      "sun_normal_see",
};

/// What the engine keeps of the pixel between two questions.
pub const kept = [_][]const u8{ "sun_normal", "sun_normal_place", "sun_shades_itself", "sun_seen" };

/// Whether a game's `file` may ask how lit another place is than the one it
/// draws. No only where that is certain from the words alone: it hands the
/// engine's functions a surface's `world_position` as it stands (`in.world_position`),
/// and makes, moves and keeps no `Surface`. A yes too many costs time to
/// compile and nothing else; a no too many would be a wrong shadow.
pub fn mayAskElsewhere(file: []const u8) bool {
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = file } };
    while (declared.next()) |each| {
        if (each.kind == .structure and carriesAPlace(each.detail)) return true;
    }
    var tokens: wgsl.Tokens = .{ .text = file };
    var before: wgsl.Token = .{ .kind = .mark, .text = ";", .at = 0 };
    while (true) {
        const token = tokens.next();
        defer before = token;
        switch (token.kind) {
            .end => return false,
            .number => {},
            .mark => if (token.is("&") and pointsAt(before, &tokens)) return true,
            .word => if (wordMayAsk(file, before, token, tokens)) return true,
        }
    }
}

fn wordMayAsk(file: []const u8, before: wgsl.Token, word: wgsl.Token, after: wgsl.Tokens) bool {
    if (word.is("Surface")) return !onlyNamesASurface(before, after.peek());
    if (word.is("world_position")) return isChanged(after);
    if (isOneOf(&kept, word.text)) return true;
    if (!after.peek().is("(") or isItsOwn(file, word.text)) return false;
    if (argumentOf(word.text)) |argument| return !handsItsOwnPlace(after, argument);
    return isOneOf(&about_anything, word.text);
}

/// Whether the file has a function of that name itself. It calls that one then, whose lines are looked through like all of the file's.
fn isItsOwn(file: []const u8, name: []const u8) bool {
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = file } };
    while (declared.next()) |each| {
        if (each.kind == .function and std.mem.eql(u8, each.name, name)) return true;
    }
    return false;
}

fn argumentOf(name: []const u8) ?usize {
    for (about_a_place) |each| {
        if (std.mem.eql(u8, each.name, name)) return each.argument;
    }
    return null;
}

fn isOneOf(names: []const []const u8, name: []const u8) bool {
    for (names) |each| {
        if (std.mem.eql(u8, each, name)) return true;
    }
    return false;
}

/// A structure of the file's own that could carry another place.
fn carriesAPlace(detail: []const u8) bool {
    var tokens: wgsl.Tokens = .{ .text = detail };
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) return false;
        if (token.is("Surface") or token.is("world_position")) return true;
    }
}

/// The type of a parameter, of a result or of a copy that begins as another
/// surface: `in: Surface)`, `-> Surface {`, `var s: Surface = in`. Not
/// `Surface(…)`, nor `var s: Surface;`, which lies at 0.
fn onlyNamesASurface(before: wgsl.Token, next: wgsl.Token) bool {
    if (before.is(":")) return next.is(")") or next.is(",") or next.is("=");
    return before.is(">") and next.is("{");
}

/// Whether what `after` begins with sets the place just named, or a part of it:
/// `.world_position.y += 1.0`.
fn isChanged(after: wgsl.Tokens) bool {
    var tokens = after;
    var token = tokens.next();
    while (token.is(".") or token.is("[")) : (token = tokens.next()) {
        if (token.is("[")) _ = tokens.skipPast("[", "]") else _ = tokens.next();
    }
    if (token.is("=")) return !tokens.peek().is("=");
    for ([_][]const u8{ "+", "-", "*", "/", "%" }) |sign| {
        if (token.is(sign)) return tokens.peek().is("=");
    }
    return false;
}

/// Whether the `&` just read makes a pointer, through which anything can be
/// changed: not `a && b` nor `a & b`.
fn pointsAt(before: wgsl.Token, tokens: *wgsl.Tokens) bool {
    if (tokens.peek().is("&")) {
        _ = tokens.next();
        return false;
    }
    return before.kind == .mark and !before.is(")") and !before.is("]");
}

/// Whether the call that `after` begins with has a surface's `world_position`,
/// and nothing else, as that argument.
fn handsItsOwnPlace(after: wgsl.Tokens, argument: usize) bool {
    var tokens = after;
    if (!tokens.next().is("(")) return false;
    var at: usize = 0;
    var depth: usize = 0;
    while (at < argument) {
        const token = tokens.next();
        if (token.kind == .end) return false;
        if (token.is("(") or token.is("[")) depth += 1;
        if (token.is(")") or token.is("]")) {
            if (depth == 0) return false;
            depth -= 1;
        }
        if (token.is(",") and depth == 0) at += 1;
    }
    if (tokens.next().kind != .word) return false;
    if (!tokens.next().is(".")) return false;
    if (!tokens.next().is("world_position")) return false;
    const end = tokens.next();
    return end.is(",") or end.is(")");
}

test {
    _ = @import("sun_asks_tests.zig");
}
