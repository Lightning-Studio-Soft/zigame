//! **Who asks how much of the sun comes to a place** (docs/RENDERING.md -> "The
//! sun meets what throws the shadow"): the last lines of every lit shader.
//!
//! The pixels of a surface ask once, together, for the places they draw
//! (`sun_see`, shaders/sun_soft.wgsl). A decal and the contact shadows ask
//! alone, and so does a game's own shader for another place than it draws, as
//! water does for its bed. That is a second copy of all the rays, or a third,
//! and Direct3D 12's old compiler (FXC) takes most of its time for them even
//! where no pixel ever comes by. So a shader's text has them only if it asks,
//! and the hard edge's reads only as often as it needs them. And under a hard
//! sun it has none of the rays there (`hardOnly`).
const std = @import("std");
const wgsl = @import("wgsl.zig");

/// What a text says of itself, and a soft sun's part.
fn head(comptime asks_elsewhere: bool, comptime sees_hard: bool) []const u8 {
    return std.fmt.comptimePrint("const SUN_ASKS_ELSEWHERE: bool = {};\nconst SUN_SEES_HARD: bool = {};\n", .{ asks_elsewhere, sees_hard });
}
const soft = @embedFile("../shaders/sun_soft.wgsl");
const hard = @embedFile("../shaders/sun_hard.wgsl");

/// Every pixel for itself and no other place, the hard sun's edge too: the engine's lit surfaces.
pub const own = head(false, true) ++ soft ++ @embedFile("../shaders/sun_own.wgsl");
/// The same, but a hard sun light by light, for a game's own shader says from which side of a leaf it asks.
pub const sides = head(false, false) ++ soft ++ @embedFile("../shaders/sun_sides.wgsl");
/// For the place that is drawn, but alone.
pub const alone = head(false, false) ++ soft ++ @embedFile("../shaders/sun_alone.wgsl");
/// Every pixel for itself, and a game's own shader for whatever place it likes.
pub const elsewhere = head(true, false) ++ soft ++ @embedFile("../shaders/sun_alone.wgsl");

/// The same ends for a scene whose sun is hard. Who asks alone reads the map as who asks light by light.
pub const own_hard = head(false, true) ++ hard ++ @embedFile("../shaders/sun_hard_own.wgsl") ++ @embedFile("../shaders/sun_own.wgsl");
pub const sides_hard = head(false, false) ++ hard ++ @embedFile("../shaders/sun_hard_sides.wgsl") ++ @embedFile("../shaders/sun_sides.wgsl");
pub const elsewhere_hard = head(true, false) ++ hard ++ @embedFile("../shaders/sun_hard_sides.wgsl") ++ @embedFile("../shaders/sun_sides.wgsl");

/// Which suns a lit shader's text can draw.
pub const Suns = enum {
    /// A soft one with its wide edges, and a hard one.
    both,
    /// A hard one. A soft one has hard edges too.
    hard,
};

/// The lit shader `text` for a hard sun alone, or null: it has none of these
/// ends, or there is no memory. Then `text` does as well, for it draws both.
/// Caller frees.
///
/// The old compiler puts every function in wherever it is called and works
/// through all of it, also behind a constant that says no: without the rays it
/// has a third less to do (docs/RENDERING.md -> "On Direct3D 12 the start is
/// another one").
pub fn hardOnly(allocator: std.mem.Allocator, text: []const u8) ?[]u8 {
    const ends = [_][2][]const u8{ .{ own, own_hard }, .{ sides, sides_hard }, .{ alone, sides_hard }, .{ elsewhere, elsewhere_hard } };
    for (ends) |end| {
        const at = std.mem.indexOf(u8, text, end[0]) orelse continue;
        return std.mem.concat(allocator, u8, &.{ text[0..at], end[1], text[at + end[0].len ..] }) catch null;
    }
    return null;
}

/// Whether a game's `file` names something that only a soft sun's part has: with
/// that gone it would not compile.
pub fn namesTheRays(file: []const u8) bool {
    var tokens: wgsl.Tokens = .{ .text = file };
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) return false;
        if (token.kind != .word or !std.ascii.startsWithIgnoreCase(token.text, "sun")) continue;
        var declared: wgsl.Declarations = .{ .tokens = .{ .text = soft } };
        while (declared.next()) |each| if (token.is(each.name)) return true;
    }
}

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
/// compile, and on Direct3D 12 the soft edge (`ForwardPipeline.keepsHardSun`);
/// a no too many would be a wrong shadow.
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

/// So often a shader with a soft sun's rays may ask the sun where Windows draws in software, in a scene without a
/// `Weather`. With a second question where light bounces, and a third without, its driver drew nonsense or never
/// ended, measured with all of `about_a_place` and `about_a_surface` (docs/RENDERING.md -> "Traps").
/// One number for both, for the light comes in behind the frames in shaders made from the same text as
/// those before it (`pipeline_share.Twin`): with another text the frame that asks would compile it itself.
pub const most_with_rays: usize = 1;

/// And so often on a graphics card through Direct3D 12, whose old compiler takes some ten seconds of a processor for
/// each question; the film of water of a `Weather` is one of them.
pub const most_worth_it: usize = 2;

/// Whether the rays are worth the time that compiler takes for them in a game's `file`.
pub fn raysAreWorthIt(file: []const u8, has_weather: bool) bool {
    return !mayAskElsewhere(file) and !asksMoreThan(file, most_worth_it - @intFromBool(has_weather));
}

/// Whether Windows' software driver gets a soft sun's rays right in a game's `file`. With a `Weather` the engine
/// lights a film of water over the shader's colour, and that is a question of its own (`zg_weather` in
/// custom_material.wgsl).
pub fn raysAreRight(file: []const u8, has_weather: bool) bool {
    return !mayAskElsewhere(file) and !asksMoreThan(file, most_with_rays - @intFromBool(has_weather));
}

/// Whether a game's `file` may ask the sun more than `most` times for one
/// pixel, with every function put in where it is called, as Direct3D 12's old
/// compiler has it.
pub fn asksMoreThan(file: []const u8, most: usize) bool {
    var count: Count = .{ .file = file, .most = most };
    count.in("surface");
    return count.asks > most;
}

const Count = struct {
    file: []const u8,
    most: usize,
    asks: usize = 0,
    /// So many bodies it looks through. A file whose functions call each other more often than that counts as one that asks too often.
    left: usize = 256,

    fn in(self: *Count, name: []const u8) void {
        var tokens: wgsl.Tokens = .{ .text = bodyOf(self.file, name) orelse return };
        if (self.left == 0) self.asks = self.most + 1 else self.left -= 1;
        while (self.asks <= self.most) {
            const token = tokens.next();
            if (token.kind == .end) return;
            if (token.kind != .word or !tokens.peek().is("(")) continue;
            if (isItsOwn(self.file, token.text)) self.in(token.text) else self.asks += @intFromBool(asksTheSun(token.text));
        }
    }
};

fn asksTheSun(name: []const u8) bool {
    return argumentOf(name) != null or isOneOf(&about_a_surface, name) or isOneOf(&about_anything, name);
}

/// What the file's own function of that name does, between its braces.
fn bodyOf(file: []const u8, name: []const u8) ?[]const u8 {
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = file } };
    while (declared.next()) |each| {
        if (each.kind != .function or !std.mem.eql(u8, each.name, name)) continue;
        var tokens: wgsl.Tokens = .{ .text = file, .at = each.at + each.name.len + each.detail.len };
        if (!tokens.next().is("{")) return null;
        return tokens.skipPast("{", "}");
    }
    return null;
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
