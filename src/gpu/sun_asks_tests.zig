//! Who asks for a soft sun (`sun_asks.zig`): that no lit shader's text holds the
//! rays more often than it follows them, which is what Direct3D 12's old
//! compiler (FXC) takes its time for, and that a game's shader which asks for
//! another place than it draws is never taken for one that doesn't.
const std = @import("std");
const custom_module = @import("custom_module.zig");
const sun_asks = @import("sun_asks.zig");
const wgsl = @import("wgsl.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

/// The functions of a shader's text, each with the ones it calls, one for every call.
const Calls = std.StringArrayHashMapUnmanaged([]const []const u8);

fn callsOf(arena: Allocator, text: []const u8) !Calls {
    var calls: Calls = .empty;
    var tokens: wgsl.Tokens = .{ .text = text };
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) break;
        if (!token.is("fn")) continue;
        const name = tokens.next().text;
        while (true) {
            const token_of_head = tokens.next();
            if (token_of_head.kind == .end) return error.FunctionWithoutABody;
            if (token_of_head.is("{")) break;
        }
        var called: std.ArrayList([]const u8) = .empty;
        var body: wgsl.Tokens = .{ .text = tokens.skipPast("{", "}") };
        while (true) {
            const word = body.next();
            if (word.kind == .end) break;
            if (word.kind == .word and body.peek().is("(")) try called.append(arena, word.text);
        }
        try calls.put(arena, name, called.items);
    }
    return calls;
}

/// How often `name` stands in what `from` becomes once every call is put in.
fn copies(calls: Calls, from: []const u8, name: []const u8) usize {
    if (std.mem.eql(u8, from, name)) return 1;
    var count: usize = 0;
    for (calls.get(from) orelse return 0) |each| count += copies(calls, each, name);
    return count;
}

/// How often the shader that begins at `entry` holds what a soft sun's rays do, and the reads of a hard edge.
pub const Copies = struct {
    rays: usize,
    hard: usize,
};

pub fn copiesIn(arena: Allocator, text: []const u8, entry: []const u8) !Copies {
    const calls = try callsOf(arena, text);
    try testing.expect(calls.contains(entry));
    for ([_][]const u8{ "sun_meets_rays", "sun_meets_hard" }) |name| try testing.expect(calls.contains(name));
    return .{ .rays = copies(calls, entry, "sun_meets_rays"), .hard = copies(calls, entry, "sun_meets_hard") };
}

const plain_file = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + in.emissive, in.alpha); }";
const water_file =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    var bed = in;
    \\    bed.world_position -= in.view_dir;
    \\    return vec4<f32>(direct_light(bed), in.alpha);
    \\}
;

test "sun asks: a soft sun's rays stand in a game's shader once, and again only where it may ask for another place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]bool{ false, true }) |skinned| {
        const plain = try custom_module.compose(arena, plain_file, skinned, .both);
        const water = try custom_module.compose(arena, water_file, skinned, .both);
        for ([_][]const u8{ "fs_custom", "fs_custom_hdr" }) |entry| {
            try testing.expectEqual(Copies{ .rays = 1, .hard = 3 }, try copiesIn(arena, plain, entry));
            // Its own question, and that of the rain's film on it.
            try testing.expectEqual(Copies{ .rays = 3, .hard = 3 }, try copiesIn(arena, water, entry));
        }
    }
}

/// A lit shader for both suns and for a hard one alone.
pub const Pair = struct { both: []const u8, hard: []const u8, entry: []const u8 };

/// That the second has none of a soft sun's rays, `reads` of a hard edge's and no name that the first lacks.
pub fn expectHardAlone(arena: Allocator, pair: Pair, reads: usize) !void {
    errdefer std.debug.print("{s}\n", .{pair.entry});
    try testing.expect((try copiesIn(arena, pair.both, pair.entry)).rays > 0);
    const calls = try callsOf(arena, pair.hard);
    try testing.expect(!calls.contains("sun_meets_rays"));
    try testing.expectEqual(reads, copies(calls, pair.entry, "sun_meets_hard"));

    var names: std.StringHashMapUnmanaged(void) = .empty;
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = pair.both } };
    while (declared.next()) |each| try names.put(arena, each.name, {});
    declared = .{ .tokens = .{ .text = pair.hard } };
    while (declared.next()) |each| try testing.expect(names.contains(each.name));
}

test "sun asks: a game's shader for a hard sun alone has none of the rays, no more of the hard reads and no name the other lacks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ plain_file, water_file }) |file| {
        // Light by light, from either side of a leaf.
        const both = try custom_module.compose(arena, file, false, .both);
        const pair = Pair{ .both = both, .hard = try custom_module.compose(arena, file, false, .hard), .entry = "fs_custom" };
        try expectHardAlone(arena, pair, 2);
        try testing.expectEqualStrings(pair.hard, sun_asks.hardOnly(arena, both).?);
        // What is short of the rays already is handed back as it is.
        try testing.expectEqual(null, sun_asks.hardOnly(arena, pair.hard));
    }
}

test "sun asks: a game's shader that uses a soft sun's part itself keeps it" {
    try testing.expect(!sun_asks.namesTheRays(plain_file));
    try testing.expect(!sun_asks.namesTheRays(water_file));
    try testing.expect(!sun_asks.namesTheRays("// sun_pcss(\nfn sun_glow(x: f32) -> f32 { return x; } fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(sun_glow(sample_sun_shadow(in.world_position, in.normal, 1.0))); }"));
    try testing.expect(sun_asks.namesTheRays("fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(sun_around(vec2<i32>(0), 1.0, 0.0, 512), 0.0, 1.0); }"));
}

test "sun asks: the questions of a game's shader are counted as its compiler has them, each function put in where it is called" {
    const Case = struct { asks: usize, file: []const u8 };
    for ([_]Case{
        .{ .asks = 1, .file = plain_file },
        .{ .asks = 1, .file = water_file },
        .{ .asks = 0, .file = "fn surface(in: Surface) -> vec4<f32> { return in.base_color; } // pbr_lighting(in)\n" },
        // One that nobody calls, and one that is called twice.
        .{ .asks = 0, .file = "fn lit(s: Surface) -> vec3<f32> { return pbr_lighting(s); } fn surface(in: Surface) -> vec4<f32> { return in.base_color; }" },
        .{ .asks = 4, .file = "fn both(s: Surface) -> vec3<f32> { return pbr_lighting(s) + direct_light(s); }\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(both(in) * both(in), 1.0); }" },
        .{ .asks = 3, .file = "fn surface(in: Surface) -> vec4<f32> { let a = sample_sun_shadow(in.world_position, in.normal, 1.0); for (var i = 0u; i < 4u; i++) { a += light_shadow(lights[i], i, in.world_position, in.normal, true); } return vec4<f32>(a + direct_light(in).x); }" },
        // A name of the file's own hides the engine's.
        .{ .asks = 0, .file = "fn direct_light(s: Surface) -> f32 { return 1.0; } fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(direct_light(in)); }" },
        .{ .asks = 0, .file = "fn surface(in: Surface) -> vec4<f32>" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.file});
        if (case.asks > 0) try testing.expect(sun_asks.asksMoreThan(case.file, case.asks - 1));
        try testing.expect(!sun_asks.asksMoreThan(case.file, case.asks));
    }
    // One that calls itself, and one whose functions call each other a billion times: no compiler gets through those.
    try testing.expect(sun_asks.asksMoreThan("fn surface(in: Surface) -> vec4<f32> { return surface(in); }", 2));
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    try file.appendSlice(testing.allocator, "fn f0() {} fn surface(in: Surface) -> vec4<f32> { f30(); return in.base_color; }");
    for (1..31) |index| try file.print(testing.allocator, " fn f{d}() {{ f{d}(); f{d}(); }}", .{ index, index - 1, index - 1 });
    try testing.expect(sun_asks.asksMoreThan(file.items, 2));
}

test "sun asks: on a graphics card a shader has a soft sun's rays that asks about its own place twice at most, with the film of water" {
    const twice = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(0.5 * (pbr_lighting(in) + direct_light(in)), 1.0); }";
    const thrice = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + direct_light(in) + direct_light(in), 1.0); }";
    for ([_]bool{ false, true }) |has_weather| {
        errdefer std.debug.print("a weather: {}\n", .{has_weather});
        try testing.expect(sun_asks.raysAreWorthIt(plain_file, has_weather));
        try testing.expectEqual(!has_weather, sun_asks.raysAreWorthIt(twice, has_weather));
        try testing.expect(!sun_asks.raysAreWorthIt(thrice, has_weather));
        try testing.expect(!sun_asks.raysAreWorthIt(water_file, has_weather));
    }
}

test "sun asks: how often a shader may ask a soft sun where Windows draws in software hangs on what the scene puts into it" {
    const none = "fn surface(in: Surface) -> vec4<f32> { return in.base_color; }";
    const twice = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(0.5 * (pbr_lighting(in) + direct_light(in)), 1.0); }";
    for ([_]bool{ false, true }) |has_weather| {
        errdefer std.debug.print("a weather: {}\n", .{has_weather});
        try testing.expect(sun_asks.raysAreRight(none, has_weather));
        // The film of water asks as well.
        try testing.expectEqual(!has_weather, sun_asks.raysAreRight(plain_file, has_weather));
        try testing.expect(!sun_asks.raysAreRight(twice, has_weather));
        try testing.expect(!sun_asks.raysAreRight(water_file, has_weather));
    }
}

test "sun asks: the lines of a game's file are where they were, whichever way the engine's part ends" {
    const allocator = testing.allocator;
    for ([_][]const u8{ plain_file, water_file }) |file| {
        const text = try custom_module.compose(allocator, file, false, .both);
        defer allocator.free(text);
        try testing.expect(std.mem.startsWith(u8, text[custom_module.custom_prefix.len..], file));
    }
}

test "sun asks: a shader that lights the place it draws asks for no other" {
    const files = [_][]const u8{
        plain_file,
        // A name for the parameter, helpers that take a surface or give one, and a copy with another look.
        \\fn lit(s: Surface, by: f32) -> vec3<f32> { return pbr_lighting(s) * by; }
        \\fn turned(s: Surface) -> Surface { var t: Surface = s; t.normal = -s.normal; t.base_color *= 0.5; return t; }
        \\fn surface(here: Surface) -> vec4<f32> { return vec4<f32>(lit(turned(here), 0.5), 1.0); }
        ,
        // The lights one by one, as a drawn look does.
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    var total = vec3<f32>(0.0);
        \\    let cluster = cluster_offsets[get_cluster_index(in.clip_position)];
        \\    for (var i = 0u; i < cluster.count && i < 8u; i++) {
        \\        let which = cluster_light_indices[cluster.offset + i];
        \\        total += light_radiance(lights[which], in.world_position) * light_shadow(lights[which], cluster_light_indices[cluster.offset + i], in.world_position, in.normal, true);
        \\    }
        \\    return vec4<f32>(total, 1.0);
        \\}
        ,
        // What only looks at the place, and words of its own that are like the engine's.
        \\// in.world_position = vec3<f32>(0.0); sample_sun_shadow(p, n, 1.0);
        \\fn shade(x: f32) -> f32 { return x * x; }
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    let p = in.world_position * 2.0 - vec3<f32>(1.0);
        \\    let on = in.world_position.y >= 1.0 && in.world_position.x == p.x;
        \\    let sun_color = shade(in.world_position[1]);
        \\    let bits = u32(p.x) & 3u;
        \\    return vec4<f32>(direct_light(in) * select(sun_color, f32(bits), on), 1.0);
        \\}
        ,
    };
    for (files) |file| {
        errdefer std.debug.print("taken for one that asks for another place:\n{s}\n", .{file});
        try testing.expect(!sun_asks.mayAskElsewhere(file));
    }
}

test "sun asks: a shader that may ask for another place than it draws is told from the rest" {
    const start = "fn surface(in: Surface) -> vec4<f32> {\n    var s = in;\n    let p = in.world_position + in.normal;\n    ";
    const files = [_][]const u8{
        water_file,
        // The place moved in a copy: whole, a part, from before the name's own dot or after an index.
        start ++ "s.world_position = p; return vec4<f32>(pbr_lighting(s), 1.0); }",
        start ++ "s.world_position.y += 1.0; return vec4<f32>(pbr_lighting(s), 1.0); }",
        start ++ "s.world_position[1] /= 2.0; return vec4<f32>(pbr_lighting(s), 1.0); }",
        start ++ "s . world_position /* so */ = p; return vec4<f32>(pbr_lighting(s), 1.0); }",
        // Handed to the engine's own functions.
        start ++ "return vec4<f32>(sample_sun_shadow(p, in.normal, 1.0)); }",
        start ++ "return vec4<f32>(sample_sun_shadow(in.world_position + in.normal, in.normal, 1.0)); }",
        start ++ "return vec4<f32>(sample_sun_shadow_tent(p, in.normal, 1.0, 1)); }",
        start ++ "return vec4<f32>(sample_cascade(0u, p, in.normal, 1.0, 1, false)); }",
        start ++ "return vec4<f32>(light_shadow(lights[0], 0u, p, in.normal, true)); }",
        start ++ "return vec4<f32>(light_shadow(lights[min(1u, 2u)], 0u, -in.world_position, in.normal, true)); }",
        start ++ "return vec4<f32>(light_shadow_tent(lights[0], 0u, p, in.normal, true, 1)); }",
        start ++ "return vec4<f32>(sun_meets_again(0u, p, in.normal, 1)); }",
        start ++ "sun_normal_place = p; return vec4<f32>(pbr_lighting(s), 1.0); }",
        // A pointer, through which anything can be changed.
        start ++ "let at = &s.world_position; *at = p; return vec4<f32>(pbr_lighting(s), 1.0); }",
        "fn move(at: ptr<function, vec3<f32>>) { *at += vec3<f32>(1.0); }\n" ++ start ++ "move(&s.world_position); return vec4<f32>(pbr_lighting(s), 1.0); }",
        // A surface that is not the pixel's: made, empty, or kept from elsewhere.
        "fn none() -> Surface { return Surface(); }\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(none()), 1.0); }",
        "fn surface(in: Surface) -> vec4<f32> { var s: Surface; s.normal = in.normal; return vec4<f32>(pbr_lighting(s), 1.0); }",
        "fn surface(in: Surface) -> vec4<f32> { var two: array<Surface, 2>; two[0] = in; return vec4<f32>(pbr_lighting(two[1]), 1.0); }",
        "alias S = Surface;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(S()), 1.0); }",
        "struct Pair { a: Surface, b: Surface };\nfn surface(in: Surface) -> vec4<f32> { var p: Pair; p.a = in; return vec4<f32>(pbr_lighting(p.b), 1.0); }",
        "struct At { world_position: vec3<f32> };\nfn surface(in: Surface) -> vec4<f32> { let at = At(in.normal); return vec4<f32>(sample_sun_shadow(at.world_position, in.normal, 1.0)); }",
    };
    for (files) |file| {
        errdefer std.debug.print("taken for one that asks for no other place:\n{s}\n", .{file});
        try testing.expect(sun_asks.mayAskElsewhere(file));
    }
}

test "sun asks: all of the engine's that asks the sun about a place is known by name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = custom_module.custom_prefix ++ custom_module.custom_asking_suffix;
    const calls = try callsOf(arena_state.allocator(), text);

    var known: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (sun_asks.about_a_place) |each| try known.put(arena_state.allocator(), each.name, {});
    for (sun_asks.about_a_surface ++ sun_asks.about_anything) |each| try known.put(arena_state.allocator(), each, {});
    for (known.keys()) |name| try testing.expect(calls.contains(name));
    // The file's own is told apart by where it stands.
    for (calls.keys()) |name| {
        if (std.mem.startsWith(u8, name, "fs_") or copies(calls, name, "sun_meets_again") == 0) continue;
        errdefer std.debug.print("{s} asks the sun, and sun_asks.zig doesn't name it\n", .{name});
        try testing.expect(known.contains(name));
    }
    // And each hands its place on under the argument that is looked at.
    var declared: wgsl.Declarations = .{ .tokens = .{ .text = text } };
    var found: usize = 0;
    while (declared.next()) |each| {
        for (sun_asks.about_a_place) |asked| {
            if (each.kind != .function or !std.mem.eql(u8, each.name, asked.name)) continue;
            var parameters = std.mem.splitScalar(u8, each.detail, ',');
            for (0..asked.argument) |_| _ = parameters.next();
            try testing.expect(std.mem.indexOf(u8, parameters.next().?, "world_pos: vec3<f32>") != null);
            found += 1;
        }
    }
    try testing.expectEqual(sun_asks.about_a_place.len, found);
}

test "sun asks: what the sun's functions find in its map they hand back in one place" {
    // With two, Direct3D 12 gave a soft sun's ground a value that nobody had set: black in the open, partly lit in a closed room
    // (docs/RENDERING.md -> "Traps").
    var tokens: wgsl.Tokens = .{ .text = @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/sun_soft.wgsl") ++ @embedFile("../shaders/pbr.wgsl") };
    var looked_at: usize = 0;
    while (true) {
        const token = tokens.next();
        if (token.kind == .end) break;
        if (!token.is("fn")) continue;
        const name = tokens.next().text;
        try testing.expect(tokens.next().is("("));
        _ = tokens.skipPast("(", ")");
        // The first word of what it hands back: a structure's has a capital.
        var structure = false;
        while (true) {
            const head = tokens.next();
            if (head.kind == .end) return error.FunctionWithoutABody;
            if (head.is("{")) break;
            if (head.kind == .word and std.ascii.isUpper(head.text[0])) structure = true;
        }
        var body: wgsl.Tokens = .{ .text = tokens.skipPast("{", "}") };
        var ways: usize = 0;
        while (true) {
            const word = body.next();
            if (word.kind == .end) break;
            if (word.is("return")) ways += 1;
        }
        const of_the_sun = std.mem.startsWith(u8, name, "sun_") or std.mem.eql(u8, name, "tent_axis");
        if (!structure or !of_the_sun) continue;
        looked_at += 1;
        errdefer std.debug.print("{s} hands back a structure in {d} places\n", .{ name, ways });
        try testing.expectEqual(1, ways);
    }
    try testing.expect(looked_at >= 8);
}
