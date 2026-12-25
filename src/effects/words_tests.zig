//! What a sentence is taken for, and what it changes.
const std = @import("std");
const words = @import("words.zig");
const tables = @import("word_tables.zig");
const ready = @import("ready.zig");
const format = @import("format.zig");
const sentence_mod = @import("sentence.zig");
const settings = @import("settings.zig");
const curve = @import("curve.zig");
const compile = @import("compile.zig");
const params = @import("params.zig");
const stage_mod = @import("stage.zig");
const definition_mod = @import("definition.zig");
const ready_tests = @import("ready_tests.zig");
const testing = std.testing;

const Made = struct {
    arena: std.heap.ArenaAllocator,
    definition: *definition_mod.Definition,
    heard: words.Heard,
    changes: []const []const u8,

    fn deinit(self: *Made) void {
        self.arena.deinit();
    }
};

/// The ready effect `sentence` is nearest to, changed as it says. What comes
/// of it is a file that can be read again, whatever the sentence was.
fn make(sentence: []const u8) !Made {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var heard = try words.read(allocator, sentence);
    const like = heard.like orelse {
        std.debug.print("nothing is near \"{s}\"\n", .{sentence});
        return error.NothingNear;
    };
    var why: format.Diag = .{};
    const definition = try format.parse(allocator, ready.find(like).?.text, &why);
    const changes = try words.apply(allocator, definition, &heard, like);
    _ = format.parse(allocator, try format.stringify(allocator, definition), &why) catch |err| {
        std.debug.print("\"{s}\", from {s}, makes a file that cannot be read: {s}\n", .{ sentence, like, why.message() });
        return err;
    };
    if (ready_tests.cutHard(definition)) |part| {
        std.debug.print("\"{s}\", from {s}: a floor or a wall cuts {s} in a line\n", .{ sentence, like, part });
        return error.CutHard;
    }
    return .{ .arena = arena, .definition = definition, .heard = heard, .changes = changes };
}

test "effects: a sentence is taken for the ready effect it speaks of" {
    const wanted = [_][2][]const u8{
        .{ "a warm camp fire with a few sparks", "fire" },
        .{ "small torch on a dungeon wall", "torch" },
        .{ "a thick black column of smoke", "smoke" },
        .{ "a big fiery explosion that shakes the camera", "explosion" },
        .{ "casting a purple spell", "magic" },
        .{ "soft green healing light rising around the player", "heal" },
        .{ "a swirling blue magic portal", "portal" },
        .{ "a black hole that swallows everything", "vortex" },
        .{ "a spinning galaxy of stars", "vortex" },
        .{ "heavy rain with splashes on the ground", "rain" },
        .{ "gentle snow falling at night", "snow" },
        .{ "dust kicked up by a heavy landing", "dust" },
        .{ "a red sword slash that follows the blade", "slash" },
        .{ "sparks when steel hits steel", "hit_metal" },
        .{ "bullet hitting a stone wall", "hit_stone" },
        .{ "splinters when a wooden crate is hit", "hit_wood" },
        .{ "blood when the monster is wounded", "hit_body" },
        .{ "a splash when something falls into the water", "splash" },
        .{ "ice shards bursting where the arrow hits glass", "hit_ice" },
        .{ "a purple lightning strike", "lightning" },
        .{ "a red laser beam", "laser" },
        .{ "muzzle flash of a rifle", "muzzle" },
        .{ "a blue force field around the ship", "shield" },
        .{ "a fireball flying with a burning tail", "fireball" },
        .{ "an ice nova bursting outwards", "nova" },
        .{ "golden fireworks over the castle", "fireworks" },
        .{ "a burning meteor crashes into the ground", "meteor" },
        .{ "a meteor falls out of the sky and explodes", "meteor" },
        .{ "a shower of meteors over the city", "meteor_shower" },
        .{ "burning asteroids rain from the sky", "meteor_shower" },
        .{ "a starburst of green stars", "starburst" },
        .{ "confetti when you win", "confetti" },
        .{ "a dark aura around the boss", "aura" },
        .{ "autumn leaves blowing by", "leaves" },
        .{ "a tornado of dust", "tornado" },
        .{ "bubbles rising in the water", "bubbles" },
        .{ "a summoning circle with glowing runes", "summon" },
        // The ones that flow, when they are asked for.
        .{ "a realistic fire", "bonfire" },
        .{ "a smoking volcano", "plume" },
        .{ "a fuel tank explodes", "fuel_blast" },
        .{ "a burning barrel of petrol", "fuel_blast" },
        // What is hit says more than what hits it and where.
        .{ "a bullet hitting a metal wall with bright sparks", "hit_metal" },
        .{ "a bullet hits a brick wall", "hit_stone" },
        .{ "a sword cutting into wood with splinters flying off", "hit_wood" },
        .{ "a purple arcane spell charging in the hand", "magic" },
        .{ "a big puff of dust when a heavy monster lands", "dust" },
        .{ "a puff of smoke", "smoke" },
        .{ "a swirling green portal with sparks around its ring", "portal" },
    };
    var wrong: usize = 0;
    for (wanted) |pair| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const heard = try words.read(arena.allocator(), pair[0]);
        const like = heard.like orelse "nothing";
        if (std.mem.eql(u8, like, pair[1])) continue;
        std.debug.print("\"{s}\" was taken for {s}, not {s}\n", .{ pair[0], like, pair[1] });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: every ready effect is what its own sentence is taken for" {
    var wrong: usize = 0;
    for (&ready.all) |*one| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        for ([_][]const u8{ one.name, one.text }) |text| {
            var sentence = text;
            if (text.ptr == one.text.ptr) {
                var why: format.Diag = .{};
                const definition = try format.parse(arena.allocator(), one.text, &why);
                sentence = definition.about.slice();
            }
            const heard = try words.read(arena.allocator(), sentence);
            const like = heard.like orelse "nothing";
            if (std.mem.eql(u8, like, one.name)) continue;
            std.debug.print("\"{s}\" was taken for {s}, not {s}\n", .{ sentence, like, one.name });
            wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: a sentence's colour, size and what it goes without are in the file" {
    var made = try make("a small blue fire with no smoke");
    defer made.deinit();
    const definition = made.definition;
    try testing.expectEqualStrings("fire", made.heard.like.?);
    try testing.expectEqualStrings("", made.heard.unused);
    try testing.expect(definition.size < 0.8 and definition.size > 0.4);
    for (definition.emitters) |*emitter| try testing.expect(std.mem.find(u8, emitter.name.slice(), "smoke") == null);
    const own = definition.settings[settings.indexOf(definition, "color").?].color.?;
    try testing.expect(own[2] > own[0] * 2);
    // What the colour drives is blue as well, not only its name.
    const light = definition.lights[0].color.sample(0.5);
    try testing.expect(light[2] > light[0]);
    try testing.expect(made.changes.len >= 3);
}

test "effects: a sentence adds what the effect has not, and tells the colours apart" {
    var made = try make("a red explosion with blue sparks");
    defer made.deinit();
    const definition = made.definition;
    const own = definition.settings[settings.indexOf(definition, "color").?].color.?;
    try testing.expect(own[0] > own[2] * 2);
    const sparks = for (definition.emitters) |*emitter| {
        if (std.mem.find(u8, emitter.name.slice(), "sparks") != null) break emitter;
    } else return error.NoSparks;
    var bluest: f32 = 0;
    for (0..9) |index| {
        const color = sparks.color.sample(@as(f32, @floatFromInt(index)) / 8);
        bluest = @max(bluest, (color[2] - color[0]) * color[3]);
    }
    try testing.expect(bluest > 0.1);

    var portal = try make("a portal with leaves");
    defer portal.deinit();
    for (portal.definition.emitters) |*emitter| {
        if (emitter.name.eql("leaves")) break;
    } else return error.NoLeaves;
}

/// `definition`'s own main colour, as a file writes it.
fn mainHex(definition: *const definition_mod.Definition, buffer: *[9]u8) []const u8 {
    for (definition.settings) |*setting| if (setting.color) |color| return curve.hexOf(color, buffer) orelse "no hex";
    return "none";
}

/// What `text` makes of the ready effect `one`.
fn changed(allocator: std.mem.Allocator, one: *const ready.Ready, text: []const u8) !*definition_mod.Definition {
    var why: format.Diag = .{};
    const definition = try format.parse(allocator, one.text, &why);
    var heard = try words.read(allocator, text);
    _ = try words.apply(allocator, definition, &heard, one.name);
    return definition;
}

/// Whether `definition` has the same part in its `list`.
fn hasSame(comptime list: []const u8, definition: *const definition_mod.Definition, part: anytype) bool {
    for (@field(definition, list)) |*other| {
        if (other.name.eql(part.name.slice())) return format.equal(@TypeOf(part.*), part, other);
    }
    return false;
}

test "effects: a part keeps the colour it was asked for, whatever colour the rest has" {
    var made = try make("a small blue campfire without smoke, with violet sparks");
    defer made.deinit();
    const violet = (try emitterOf(made.definition, "sparks")).color.sample(0.5);
    errdefer std.debug.print("the violet sparks are {any}\n", .{violet});
    try testing.expect(violet[2] > 3 * violet[0] and violet[0] > 2 * violet[1]);

    const green = curve.parseHex("#3ee05a").?;
    var painted: usize = 0;
    var wrong: usize = 0;
    for (&ready.all, 0..) |*one, turn| for (&tables.extras, 0..) |*row, place| {
        var each = std.mem.tokenizeScalar(u8, row.words, ' ');
        const what = each.next().?;
        // A quarter of them all, but for what has no colour. What an effect is
        // called is no part of it.
        if ((turn + place) % 4 != 0 or std.mem.eql(u8, row.parts, "shake")) continue;
        const own = &one.words;
        if (sentence_mod.isAny(own.names, what) or sentence_mod.isAny(own.loose, what) or sentence_mod.isAny(own.stuff, what)) continue;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var names = std.mem.tokenizeScalar(u8, own.names, ' ');
        const name = names.next().?;
        var why: format.Diag = .{};
        const plain = try format.parse(allocator, one.text, &why);
        const alone = try changed(allocator, one, try std.fmt.allocPrint(allocator, "a {s} with green {s}", .{ name, what }));
        const blue = try changed(allocator, one, try std.fmt.allocPrint(allocator, "a blue {s} with green {s}", .{ name, what }));
        const index = settings.indexOf(blue, "color");
        // Smoke is all that has a plume's colour, so that is the plume's.
        if (index) |at| if (std.mem.eql(f32, &alone.settings[at].color.?, &green)) continue;
        for ([_]bool{ false, true }) |in_a_game| {
            if (in_a_game and index != null) try settings.settle(blue, "color", .{ .color = .{ 1, 0, 0, 1 } });
            inline for (definition_mod.part_lists) |list| {
                for (@field(alone, list)) |*part| {
                    if (hasSame(list, plain, part)) continue;
                    painted += 1;
                    if (hasSame(list, blue, part)) continue;
                    std.debug.print("a blue {s} with green {s}: `{s}` is not that green{s}\n", .{ name, what, part.name.slice(), if (in_a_game) " once a game makes it red" else "" });
                    wrong += 1;
                }
            }
        }
    };
    try testing.expectEqual(@as(usize, 0), wrong);
    try testing.expect(painted > 200);

    var plume = try make("a plume with green smoke");
    defer plume.deinit();
    const color = &plume.definition.settings[settings.indexOf(plume.definition, "color").?];
    try testing.expectEqual(green, color.color.?);
    // The one seen from afar as well.
    try testing.expectEqual(@as(usize, 2), color.drives.len);
}

test "effects: two words for one colour are one, and its name counts for more than stuff of another" {
    var wrong: usize = 0;
    for ([_][3][]const u8{
        // The sentence, its colour, and what is told to be left.
        .{ "an icy blue sword slash", "#9fdcff", "" },
        .{ "an ice blue shield", "#9fdcff", "" },
        .{ "a navy blue fire", "#2040a0", "" },
        .{ "a toxic green cloud", "#86f03c", "" },
        .{ "a blood red explosion", "#a00c12", "" },
        .{ "an evil red portal", "#ff3322", "" },
        .{ "a cursed green fire", "#3ee05a", "" },
        .{ "a holy white shield", "#ffffff", "" },
        .{ "a purple void portal", "#9a4bff", "" },
        .{ "a portal from navy blue to blood red", "#2040a0", "" },
        .{ "a fire with a navy blue core", "#ff7a1a", "navy blue core" },
        .{ "a red and blue fire", "#ff3322", "blue" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        var buffer: [9]u8 = undefined;
        const color = mainHex(made.definition, &buffer);
        if (std.mem.eql(u8, color, row[1]) and std.mem.eql(u8, made.heard.unused, row[2])) continue;
        std.debug.print("\"{s}\" is {s}, not {s}, and told is \"{s}\"\n", .{ row[0], color, row[1], made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // A part's colour is said the same way.
    var part = try make("a portal with icy blue sparks");
    defer part.deinit();
    var other = try make("a portal with icy sparks");
    defer other.deinit();
    try testing.expect(hasSame("emitters", other.definition, try emitterOf(part.definition, "sparks")));
    try testing.expectEqualStrings("", part.heard.unused);
}

test "effects: colours side by side are one that lies between them, unless they are further apart than red and yellow" {
    var wrong: usize = 0;
    for ([_][3][]const u8{
        // The sentence, its colour, and what is told to be left.
        .{ "a blue-white lightning bolt", "#9fc7ff", "" },
        .{ "a purple pink portal", "#ca69e6", "" },
        .{ "a red yellow fire", "#ff9736", "" },
        .{ "a bluish flame", "#3a8bff", "" },
        .{ "an icy blue white shield", "#d0eeff", "" },
        .{ "a silver grey smoke", "#aab0bb", "" },
        .{ "a fire from red yellow to blue white", "#ff9736", "" },
        .{ "an evil black fire", tables.black_light, "" },
        // Teal, which has a name of its own.
        .{ "a blue green portal", "#22d0bc", "" },
        .{ "a red blue fire", "#ff3322", "blue" },
        .{ "a black red fire", tables.black_light, "red" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        var buffer: [9]u8 = undefined;
        const color = mainHex(made.definition, &buffer);
        if (std.mem.eql(u8, color, row[1]) and std.mem.eql(u8, made.heard.unused, row[2])) continue;
        std.debug.print("\"{s}\" is {s}, not {s}, and told is \"{s}\"\n", .{ row[0], color, row[1], made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    var part = try make("a portal with blue-white sparks");
    defer part.deinit();
    var other = try make("a portal with #9fc7ff sparks");
    defer other.deinit();
    try testing.expect(hasSame("emitters", other.definition, try emitterOf(part.definition, "sparks")));
}

test "effects: what is made of fire or lightning has its colour, unless it says another" {
    var wrong: usize = 0;
    for ([_][2][]const u8{
        .{ "a fire portal", "#ff8c1e" },
        .{ "a burning shield", "#ff8c1e" },
        .{ "a fiery nova", "#ff8c1e" },
        .{ "a portal of fire", "#ff8c1e" },
        .{ "a fire tornado", "#ff8c1e" },
        .{ "a fire portal with blue sparks", "#ff8c1e" },
        .{ "a nova of lightning", "#80a8ff" },
        .{ "a lightning aura", "#80a8ff" },
        .{ "a shield of green lightning", "#3ee05a" },
        .{ "a blue fire portal", "#3a8bff" },
        .{ "a fiery red portal", "#ff3322" },
        .{ "a fire portal from blue to red", "#3a8bff" },
        // It is as good as that already, or fire is what it has besides.
        .{ "a lightning portal", "#2a8cff" },
        .{ "a fire explosion", "#ff7a1a" },
        .{ "a portal with flames", "#2a8cff" },
        .{ "a portal and flames", "#2a8cff" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        var buffer: [9]u8 = undefined;
        const color = mainHex(made.definition, &buffer);
        // The answer names one colour, not first the one of fire.
        var said: usize = 0;
        for (made.changes) |change| said += @intFromBool(std.mem.startsWith(u8, change, "color "));
        if (std.mem.eql(u8, color, row[1]) and made.heard.unused.len == 0 and said < 2) continue;
        std.debug.print("\"{s}\" is {s}, not {s}, said {d} times, and told is \"{s}\"\n", .{ row[0], color, row[1], said, made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: of two things side by side each has its own colour" {
    // In a pale hit, flames as pale as that would burn out to white.
    for ([_][]const u8{ "lightning and fire", "a slash of fire", "a hit with flames", "a magic spell with fire" }) |said| {
        var both = try make(said);
        defer both.deinit();
        var why: format.Diag = .{};
        const fireball = try format.parse(both.arena.allocator(), ready.find("fireball").?.text, &why);
        const flames = &(try emitterOf(both.definition, "flames")).heat.?;
        const own = &(try emitterOf(fireball, "flames")).heat.?;
        errdefer std.debug.print("the flames of \"{s}\" are {any}, not {any}\n", .{ said, mostVivid(flames), mostVivid(own) });
        for (0..9) |index| {
            const along = @as(f32, @floatFromInt(index)) / 8;
            for (flames.sample(along), own.sample(along)) |is, was| try testing.expectApproxEqAbs(was, is, 0.01);
        }
    }
    // Orange arcs could not be seen in a fireball, nor brown ones in the dust.
    for ([_][]const u8{ "fire and lightning", "a fireball with lightning", "a tornado with lightning", "a purple portal with lightning" }) |said| {
        var made = try make(said);
        defer made.deinit();
        for ([_]bool{ false, true }) |in_a_game| {
            if (in_a_game) try settings.settle(made.definition, "color", .{ .color = .{ 1, 0, 0, 1 } });
            const arcs = for (made.definition.beams) |*beam| {
                if (beam.name.eql("arcs")) break mostVivid(&beam.color);
            } else return error.NoArcs;
            errdefer std.debug.print("the arcs of \"{s}\" are {any}{s}\n", .{ said, arcs, if (in_a_game) " once a game makes it red" else "" });
            try testing.expect(arcs[2] > 2 * arcs[0]);
        }
    }
}

test "effects: dust, leaves and drops look like what they are, whatever they fly about in" {
    for ([_][3][]const u8{
        .{ "a portal with dust", "puffs", "dust" },
        .{ "a punch with dust", "puffs", "dust" },
        .{ "a fire portal with leaves", "leaves", "leaves" },
        .{ "a magic spell with drops", "drops", "splash" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        var why: format.Diag = .{};
        const lender = try format.parse(made.arena.allocator(), ready.find(row[2]).?.text, &why);
        const own = (try emitterOf(lender, row[1])).color.sample(0.5);
        for ([_]bool{ false, true }) |in_a_game| {
            if (in_a_game) try settings.settle(made.definition, "color", .{ .color = .{ 0, 0, 1, 1 } });
            const color = (try emitterOf(made.definition, row[1])).color.sample(0.5);
            errdefer std.debug.print("the {s} of \"{s}\" are {any}, not {any}{s}\n", .{ row[1], row[0], color, own, if (in_a_game) " once a game makes it blue" else "" });
            try testing.expectEqual(own, color);
        }
    }
    // (All of a healing that is said to be green is green, its leaves too.)
}

test "effects: of two things it is made of, the second keeps its own colour" {
    var wrong: usize = 0;
    for ([_]struct { said: []const u8, color: []const u8, warm_flames: bool, warm_arcs: bool }{
        .{ .said = "a slash of fire and lightning", .color = "#ff8c1e", .warm_flames = true, .warm_arcs = false },
        .{ .said = "a fire and lightning portal", .color = "#ff8c1e", .warm_flames = true, .warm_arcs = false },
        .{ .said = "a portal of lightning and fire", .color = "#2a8cff", .warm_flames = true, .warm_arcs = false },
        // A colour that is said is that of all it is made of. What it has
        // besides is what it is.
        .{ .said = "a red slash of fire and lightning", .color = "#ff3322", .warm_flames = true, .warm_arcs = true },
        .{ .said = "a blue portal of fire and lightning", .color = "#3a8bff", .warm_flames = false, .warm_arcs = false },
        .{ .said = "a portal with fire and lightning", .color = "#2a8cff", .warm_flames = true, .warm_arcs = false },
        .{ .said = "a blue portal with fire and lightning", .color = "#3a8bff", .warm_flames = true, .warm_arcs = false },
    }) |row| {
        var made = try make(row.said);
        defer made.deinit();
        var buffer: [9]u8 = undefined;
        const color = mainHex(made.definition, &buffer);
        const flames = mostVivid(&(try emitterOf(made.definition, "flames")).heat.?);
        const arcs = for (made.definition.beams) |*beam| {
            if (beam.name.eql("arcs")) break mostVivid(&beam.color);
        } else return error.NoArcs;
        const right = (flames[0] > flames[2]) == row.warm_flames and (arcs[0] > arcs[2]) == row.warm_arcs;
        if (right and std.mem.eql(u8, color, row.color) and made.heard.unused.len == 0) continue;
        std.debug.print("\"{s}\" is {s}, not {s}, its flames {any}, its arcs {any}, and told is \"{s}\"\n", .{ row.said, color, row.color, flames, arcs, made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // Fire that is said twice is one fire, which a game's colour still turns.
    var once = try make("a fire portal");
    defer once.deinit();
    var twice = try make("a burning fire portal");
    defer twice.deinit();
    const color = settings.indexOf(once.definition, "color").?;
    try testing.expectEqual(once.definition.settings[color].drives.len, twice.definition.settings[color].drives.len);
}

test "effects: a sentence recolours what has its colour from its speed, once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var why: format.Diag = .{};
    const definition = try format.parse(allocator,
        \\{"emitters": [{"name": "sparks", "burst": 9, "speed": [2, 8], "color": ["#ffffff", "#ffffff00"], "by_speed": {"speed": [2, 8], "color": ["#ff3000", "#ffffff"]}}]}
    , &why);
    var heard = try words.read(allocator, "an explosion with fast blue sparks");
    _ = try words.apply(allocator, definition, &heard, "explosion");
    const sparks = &definition.emitters[0];
    // By its age it is still white; slow it is blue, not red and not black.
    try testing.expectEqual([4]f32{ 1, 1, 1, 1 }, sparks.color.sample(0));
    const slow = sparks.by_speed.?.color.sample(0);
    errdefer std.debug.print("slow {any}, speeds {any} of {any}\n", .{ slow, sparks.by_speed.?.speed, sparks.speed });
    try testing.expect(slow[2] > 0.3 and slow[2] > 2 * slow[0]);
    try testing.expect(sparks.speed.high > 8);
    try testing.expectEqual(sparks.speed, sparks.by_speed.?.speed);
}

test "effects: how much of it a sentence wants counts, also when the effect is known by that word" {
    var plain = try make("rain");
    defer plain.deinit();
    var rain = try make("heavy rain that splashes on the ground");
    defer rain.deinit();
    try testing.expectApproxEqRel(1.8 * (try emitterOf(plain.definition, "drops")).rate, (try emitterOf(rain.definition, "drops")).rate, 1e-3);
    try testing.expectEqualStrings("", rain.heard.unused);
    var drops = try make("heavy rain with large drops");
    defer drops.deinit();
    for ([_][]const u8{ "drops", "near_drops" }) |name| {
        try testing.expectApproxEqRel(1.5 * (try emitterOf(plain.definition, name)).size.high, (try emitterOf(drops.definition, name)).size.high, 1e-3);
    }
    try testing.expectEqual(plain.definition.emitters.len, drops.definition.emitters.len);
    var snow = try make("a gentle snowfall");
    defer snow.deinit();
    try testing.expect(snow.definition.speed < 0.8);
    var blast = try make("a big explosion with flying rocks");
    defer blast.deinit();
    try testing.expectApproxEqRel(@as(f32, 1.5), blast.definition.size, 1e-4);
    try testing.expectEqualStrings("", blast.heard.unused);
}

fn emitterOf(definition: *definition_mod.Definition, name: []const u8) !*definition_mod.Emitter {
    const index = settings.emitterNamed(definition, name) orelse {
        std.debug.print("no emitter is called {s}\n", .{name});
        return error.NoSuchEmitter;
    };
    return &definition.emitters[index];
}

test "effects: when it happens is no part of what it looks like" {
    var made = try make("a small explosion when a huge blue robot falls over");
    defer made.deinit();
    try testing.expectEqualStrings("explosion", made.heard.like.?);
    try testing.expectApproxEqRel(@as(f32, 0.65), made.definition.size, 1e-4);
    const own = made.definition.settings[settings.indexOf(made.definition, "color").?].color.?;
    try testing.expect(own[0] > own[2]);
    try testing.expectEqualStrings("", made.heard.unused);
    // What it has then is still heard.
    var smoky = try make("a fire when the lamp falls, with black smoke");
    defer smoky.deinit();
    const smoke = try emitterOf(smoky.definition, "smoke");
    const color = smoke.color.sample(0.5);
    try testing.expect(@max(color[0], @max(color[1], color[2])) < 0.05);
    try testing.expectEqualStrings("", smoky.heard.unused);
}

/// How much more green than red and blue `emitter` is at its greenest.
fn greenest(emitter: *const definition_mod.Emitter) f32 {
    var most: f32 = -1;
    for (0..9) |index| {
        const color = emitter.color.sample(@as(f32, @floatFromInt(index)) / 8);
        most = @max(most, (color[1] - @max(color[0], color[2])) * color[3]);
    }
    return most;
}

/// How many parts `definition` has, of any kind.
fn partsOf(definition: *const definition_mod.Definition) usize {
    var count: usize = 0;
    inline for (definition_mod.part_lists) |list| count += @field(definition, list).len;
    return count;
}

test "effects: what an effect has already is not lent to it a second time" {
    var wrong: usize = 0;
    for ([_][2][]const u8{
        .{ "a swirling green portal with sparks around its ring", "portal" },
        .{ "a portal with a ring", "portal" },
        .{ "a hit with a flash", "hit" },
        .{ "a hit with a shockwave", "hit" },
        .{ "a gunshot with a bright flash", "muzzle" },
        .{ "a healing spell with plus signs", "heal" },
        // The blast that a meteor plays has it, and a firework's stars.
        .{ "a meteor with a shockwave", "meteor" },
        .{ "fireworks with glitter", "fireworks" },
        .{ "a meteor shower with rocks", "meteor_shower" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        var why: format.Diag = .{};
        const plain = try format.parse(made.arena.allocator(), ready.find(row[1]).?.text, &why);
        if (std.mem.eql(u8, made.heard.like.?, row[1]) and partsOf(plain) == partsOf(made.definition) and made.heard.unused.len == 0) continue;
        std.debug.print("\"{s}\" is a {s} of {d} parts, not a {s} of {d}, and told is \"{s}\"\n", .{ row[0], made.heard.like.?, partsOf(made.definition), row[1], partsOf(plain), made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: the rain is all round, and only what is as wide or has no place is lent to it" {
    for ([_][]const u8{ "rain", "snow", "falling leaves" }) |weather| for ([_][]const u8{ "sparks", "flames", "lightning", "smoke" }) |what| {
        const sentence = try std.fmt.allocPrint(testing.allocator, "{s} with {s}", .{ weather, what });
        defer testing.allocator.free(sentence);
        var made = try make(sentence);
        defer made.deinit();
        var why: format.Diag = .{};
        const plain = try format.parse(made.arena.allocator(), ready.find(made.heard.like.?).?.text, &why);
        errdefer std.debug.print("\"{s}\" has {d} parts, not {d}, and told is \"{s}\"\n", .{ sentence, partsOf(made.definition), partsOf(plain), made.heard.unused });
        try testing.expectEqual(partsOf(plain), partsOf(made.definition));
        try testing.expectEqualStrings(what, made.heard.unused);
    };
    var leafy = try make("rain with leaves");
    defer leafy.deinit();
    try testing.expect(has(leafy.definition, "leaves"));
    try testing.expectEqualStrings("", leafy.heard.unused);
}

test "effects: a part from another effect takes the colour of what it joins, its size and its end" {
    var made = try make("a soft green healing glow with rising leaves");
    defer made.deinit();
    const leaves = try emitterOf(made.definition, "leaves");
    errdefer std.debug.print("green {d}, life {d}..{d}, box {any}, from {any}, unused \"{s}\"\n", .{ greenest(leaves), leaves.life.low, leaves.life.high, leaves.shape.size, leaves.offset, made.heard.unused });
    try testing.expect(greenest(leaves) > 0.05);
    // It ends as the healing does, and stays about it.
    try testing.expect(leaves.life.high < 2.5);
    try testing.expect(leaves.shape.size[0] < 5);
    // They rise.
    for (leaves.forces) |*force| if (force.kind == .wind) try testing.expect(force.to[1] > 0);
    try testing.expect(leaves.offset[1] < 1.5);
    try testing.expectEqualStrings("", made.heard.unused);
    // Another colour given by a game reaches them too.
    try settings.settle(made.definition, "color", .{ .color = .{ 1, 0, 0, 1 } });
    try testing.expect(greenest(leaves) < 0);
    // The answer names the colour that came of "soft green".
    const said = for (made.changes) |change| {
        if (std.mem.startsWith(u8, change, "color #")) break true;
    } else false;
    try testing.expect(said);

    var ringed = try make("green fire with a shockwave");
    defer ringed.deinit();
    const wave = try emitterOf(ringed.definition, "wave");
    try testing.expect(greenest(wave) > 0.05);

    // Sparks off a stone stay hot: the stone's colour is not theirs.
    var stone = try make("a bullet hits a brick wall with sparks");
    defer stone.deinit();
    const sparks = try emitterOf(stone.definition, "sparks");
    const hot = mostVivid(&sparks.by_speed.?.color);
    try testing.expect(hot[0] > 2 * hot[2]);
}

/// How many particles the emitter called `name` makes from second `start` of
/// the effect to second `end`.
fn born(made: *Made, name: []const u8, start: f32, end: f32) !u32 {
    const compiled = try compile.compile(made.arena.allocator(), made.definition);
    _ = try emitterOf(made.definition, name);
    const birth = &compiled.emitters[settings.emitterNamed(made.definition, name).?].birth;
    var state: compile.Birth.State = .{};
    var count: u32 = 0;
    for (0..compile.stepsOf(end)) |step| {
        const some = birth.take(&state, @intCast(step), 5, 0);
        if (step >= compile.stepsOf(start)) count += some;
    }
    return count;
}

test "effects: what is lent to an effect that is soon over is there before it ends" {
    var wrong: usize = 0;
    for ([_]struct { said: []const u8, part: []const u8, least: u32, most: u32 }{
        // Two flames a second are a camp fire, and nothing to a hit.
        .{ .said = "a flaming sword slash", .part = "flames", .least = 2, .most = 30 },
        .{ .said = "lightning and fire", .part = "flames", .least = 8, .most = 30 },
        .{ .said = "a hit with flames", .part = "flames", .least = 8, .most = 30 },
        // Those of a hit on metal: a camp fire's few would drift upwards.
        .{ .said = "a hit with sparks", .part = "sparks", .least = 30, .most = 60 },
        .{ .said = "a bullet hits a brick wall with smoke", .part = "smoke", .least = 4, .most = 12 },
        // They come half a second into the spell they are from.
        .{ .said = "a hit with glitter", .part = "sparkles", .least = 30, .most = 60 },
        .{ .said = "a nova with runes", .part = "runes", .least = 10, .most = 40 },
        .{ .said = "a hit with bubbles", .part = "bubbles", .least = 8, .most = 40 },
    }) |row| {
        var made = try make(row.said);
        defer made.deinit();
        const count = try born(&made, row.part, 0, @max(0.1, made.definition.length / 3));
        if (count >= row.least and count <= row.most) continue;
        std.debug.print("\"{s}\" has {d} of its {s} in its first third, not {d} to {d}\n", .{ row.said, count, row.part, row.least, row.most });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: what bursts once in its own effect is there all the time in one that goes on" {
    for ([_][2][]const u8{
        .{ "a portal with stars", "sparkles" },
        .{ "a shield with ice shards", "shards" },
        .{ "a fire with bubbles", "bubbles" },
    }) |row| {
        var made = try make(row[0]);
        defer made.deinit();
        for (0..8) |half| {
            const start = made.definition.warm + 0.5 * @as(f32, @floatFromInt(half));
            const count = try born(&made, row[1], start, start + 0.5);
            errdefer std.debug.print("\"{s}\" makes {d} of its {s} from {d} s on\n", .{ row[0], count, row[1], start });
            try testing.expect(count >= 2);
        }
    }
    // One circle after the other, the next before the last is gone, and the
    // first when the shield appears.
    var circled = try make("a shield with a magic circle");
    defer circled.deinit();
    const circle = try emitterOf(circled.definition, "circle");
    errdefer std.debug.print("the circle: {d} a second, for {d} s, {d} s in\n", .{ circle.rate, circle.life.low, circled.definition.warm });
    try testing.expect(circle.rate * circle.life.low > 1 and circle.rate * circle.life.high < 2);
    try testing.expect(circled.definition.warm >= circle.life.high);
    // A wave comes once a turn.
    var waves = try make("a portal with a shockwave");
    defer waves.deinit();
    const turn = waves.definition.length;
    try testing.expectEqual(@as(u32, 1), try born(&waves, "wave", 0, turn));
    try testing.expectEqual(@as(u32, 1), try born(&waves, "wave", turn, 2 * turn));
}

test "effects: a hit with flames stays where it is, in the air, and a flaming blade swings" {
    for ([_]struct { said: []const u8, motion: stage_mod.Motion = .still }{
        // A fireball leaves its flames on its way. A hit goes nowhere.
        .{ .said = "a hit with flames" },
        .{ .said = "a magic spell with fire" },
        .{ .said = "a flaming sword slash", .motion = .swing },
        // Bubbles rise from the ground, a circle lies on it, dust stands on it
        // in a ring: about something in the air they are all round.
        .{ .said = "a coin pickup with bubbles" },
        .{ .said = "a magic spell with a magic circle" },
        .{ .said = "a punch with dust" },
    }) |row| {
        var made = try make(row.said);
        defer made.deinit();
        const motion = stage_mod.motionFor(made.definition);
        const height = stage_mod.heightFor(made.definition, motion);
        errdefer std.debug.print("\"{s}\" goes {t}, and is shown {d} m up; told is \"{s}\"\n", .{ row.said, motion, height, made.heard.unused });
        try testing.expectEqual(row.motion, motion);
        try testing.expect(height > 1);
        try testing.expectEqualStrings("", made.heard.unused);
    }
    // A ring on the ground under a portal lies there still.
    var portal = try make("a portal with a shockwave");
    defer portal.deinit();
    try testing.expectEqual(definition_mod.Facing.up, (try emitterOf(portal.definition, "wave")).facing);
}

test "effects: what is lent to an effect is where that is, and as large" {
    // Flames of a portal stand on the ground, as large as they are.
    for ([_][]const u8{ "a fire portal", "a burning shield" }) |said| {
        var made = try make(said);
        defer made.deinit();
        const flames = try emitterOf(made.definition, "flames");
        const foot = flames.offset[1] - 0.5 * flames.size.high;
        errdefer std.debug.print("\"{s}\": flames of {d} m from {d} m on\n", .{ said, flames.size.high, foot });
        try testing.expect(@abs(foot) < 0.25 and flames.size.high > 1.4);
    }
    // Arcs are about what is in the air, and about a hit's own size.
    for ([_][]const u8{ "a hit with lightning", "a fireball with lightning" }) |said| {
        var made = try make(said);
        defer made.deinit();
        const arcs = for (made.definition.beams) |*beam| {
            if (beam.name.eql("arcs")) break beam;
        } else return error.NoArcs;
        errdefer std.debug.print("\"{s}\": arcs from {any} to {any}\n", .{ said, arcs.from, arcs.to });
        try testing.expectApproxEqAbs(@as(f32, 0), 0.5 * (arcs.from[1] + arcs.to[1]), 0.01);
        if (made.definition.length < 1) try testing.expect(arcs.to[1] - arcs.from[1] < 1.3);
    }
    // Whatever was lent to it before.
    var leafy = try make("a hit with leaves and lightning");
    defer leafy.deinit();
    var bare = try make("a hit with lightning");
    defer bare.deinit();
    try testing.expect(format.equal([]definition_mod.Beam, &leafy.definition.beams, &bare.definition.beams));
    // A spell's sparkles are about the hand, a portal's about its middle.
    var portal = try make("a portal with stars");
    defer portal.deinit();
    const height = (try emitterOf(portal.definition, "sparkles")).offset[1];
    errdefer std.debug.print("the sparkles are {d} m up\n", .{height});
    try testing.expect(height > 1.1 and height < 1.5);
    // An explosion's flash is eight metres wide, and its scorch mark four.
    // How far a stone's chips fly does not make a hit that large.
    var flashed = try make("a bullet hits a brick wall with a flash");
    defer flashed.deinit();
    const flash = try emitterOf(flashed.definition, "flash");
    errdefer std.debug.print("the flash is {d} m wide, fades {any} m before a wall and is {d} m nearer\n", .{ flash.size.high, flash.soft, flash.nearer });
    try testing.expect(flash.size.high < 2.5);
    // One that small would be gone if it faded as far from the wall as a large
    // one does.
    try testing.expect((flash.soft orelse 0) < 0.5 * flash.size.high and flash.nearer < 0.5 * flash.size.high);
    var scorched = try make("a hit with a scorch mark");
    defer scorched.deinit();
    const mark = for (scorched.definition.decals) |*decal| {
        if (decal.name.eql("scorch")) break decal.size.high;
    } else return error.NoMark;
    errdefer std.debug.print("the mark is {d} m wide\n", .{mark});
    try testing.expect(mark < 2);
}

test "effects: how long it lasts, once or for ever, and what nothing was made of" {
    var short = try make("a fire for 3 seconds");
    defer short.deinit();
    try testing.expect(!short.definition.loop);
    try testing.expectEqual(@as(f32, 3), short.definition.length);
    var endless = try make("an endless explosion of confetti");
    defer endless.deinit();
    try testing.expect(endless.definition.loop);
    var odd = try make("a fire that plays the trumpet");
    defer odd.deinit();
    try testing.expectEqualStrings("plays trumpet", odd.heard.unused);
    // What it does already is no work that is left.
    var hole = try make("a black hole that swallows everything");
    defer hole.deinit();
    try testing.expectEqualStrings("", hole.heard.unused);
}

/// Seconds until nothing of `definition` moves any more, as fast as it goes.
fn seenFor(arena: std.mem.Allocator, definition: *definition_mod.Definition) !f32 {
    const compiled = try compile.compile(arena, definition);
    return @as(f32, @floatFromInt(compiled.length + compiled.moves)) / params.steps_per_second / definition.speed;
}

test "effects: one that ends by itself is seen for as long as the sentence says" {
    const Case = struct { sentence: []const u8, seconds: f32 };
    var wrong: usize = 0;
    for ([_]Case{
        .{ .sentence = "an explosion that lasts 2 seconds", .seconds = 2 },
        .{ .sentence = "a puff of dust for 1 second", .seconds = 1 },
        .{ .sentence = "a puff of dust for a second", .seconds = 1 },
        .{ .sentence = "a healing glow for 3 seconds", .seconds = 3 },
        .{ .sentence = "a splash that is over in half a second", .seconds = 0.5 },
        .{ .sentence = "a blast lasting 0.1 min", .seconds = 6 },
        // As long as it is, however fast it was asked to be.
        .{ .sentence = "a fast explosion that lasts 2 seconds", .seconds = 2 },
    }) |case| {
        var made = try make(case.sentence);
        defer made.deinit();
        const seen = try seenFor(made.arena.allocator(), made.definition);
        if (@abs(seen - case.seconds) < 0.05 * case.seconds and made.heard.unused.len == 0) continue;
        std.debug.print("\"{s}\" is seen for {d:.2} s; unused \"{s}\"\n", .{ case.sentence, seen, made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: what goes on stops when a sentence says so, and goes on when it says that" {
    for ([_][]const u8{ "an explosion that never stops", "an endless explosion", "an explosion that doesn't end" }) |sentence| {
        var made = try make(sentence);
        defer made.deinit();
        errdefer std.debug.print("\"{s}\"\n", .{sentence});
        try testing.expect(made.definition.loop);
        try testing.expectEqualStrings("", made.heard.unused);
    }
    for ([_][]const u8{ "a fire that doesn't loop", "a one shot fire", "a fire that burns once" }) |sentence| {
        var made = try make(sentence);
        defer made.deinit();
        errdefer std.debug.print("\"{s}\"\n", .{sentence});
        try testing.expect(!made.definition.loop);
        try testing.expectEqualStrings("", made.heard.unused);
    }
}

/// Whether an emitter whose name begins with `name` is there.
fn has(definition: *const definition_mod.Definition, name: []const u8) bool {
    for (definition.emitters) |*emitter| if (std.mem.startsWith(u8, emitter.name.slice(), name)) return true;
    return false;
}

test "effects: what a sentence goes without ends at a comma and at a full stop" {
    for ([_][]const u8{
        "a campfire, no smoke, lots of sparks",
        "A blue fire without smoke. It has big sparks.",
        "a campfire without smoke, bright sparks",
        "a fire that doesn't smoke",
    }) |sentence| {
        var made = try make(sentence);
        defer made.deinit();
        errdefer std.debug.print("\"{s}\": unused \"{s}\"\n", .{ sentence, made.heard.unused });
        try testing.expect(!has(made.definition, "smoke"));
        try testing.expect(has(made.definition, "sparks"));
        try testing.expectEqualStrings("", made.heard.unused);
    }
    var bare = try make("a fire without smoke, sparks or sound");
    defer bare.deinit();
    try testing.expect(!has(bare.definition, "smoke") and !has(bare.definition, "sparks"));
    try testing.expectEqual(@as(usize, 0), bare.definition.sounds.len);
}

test "effects: light rain is thin rain, and has no lamp" {
    for ([_][]const u8{ "light rain", "light snow" }, [_][]const u8{ "rain", "snow" }) |sentence, name| {
        var made = try make(sentence);
        defer made.deinit();
        var why: format.Diag = .{};
        const plain = try format.parse(made.arena.allocator(), ready.find(name).?.text, &why);
        try testing.expectEqualStrings(name, made.heard.like.?);
        try testing.expectEqual(plain.lights.len, made.definition.lights.len);
        try testing.expect(made.definition.emitters[0].rate < 0.7 * plain.emitters[0].rate);
        try testing.expectEqualStrings("", made.heard.unused);
    }
    // A lamp is one: with a light of its own, it is named as a thing.
    var lit = try make("rain with a light");
    defer lit.deinit();
    try testing.expectEqual(@as(usize, 1), lit.definition.lights.len);
}

test "effects: what stands right before its name says how all of it is, and what it has besides" {
    for ([_][2][]const u8{
        .{ "a red and smoky portal", "a red portal with smoke" },
        // (Fire and lightning are more than that: what is made of them has
        // their colour, and what only has some besides has not.)
        .{ "a huge blue smoky portal", "a huge blue portal with smoke" },
        .{ "a red, smoky explosion", "a red explosion with smoke" },
        .{ "a portal and then black smoke", "a portal with black smoke" },
        .{ "a portal of smoke", "a portal with smoke" },
        .{ "a portal surrounded by blue flames", "a portal with blue flames" },
        .{ "a torch casting shadows", "a torch that casts shadows" },
    }) |pair| {
        errdefer std.debug.print("\"{s}\" is not \"{s}\"\n", .{ pair[0], pair[1] });
        var one = try make(pair[0]);
        defer one.deinit();
        var other = try make(pair[1]);
        defer other.deinit();
        try testing.expectEqualStrings("", one.heard.unused);
        const allocator = one.arena.allocator();
        try testing.expectEqualStrings(try format.stringify(allocator, other.definition), try format.stringify(allocator, one.definition));
    }
}

test "effects: a word nothing was made of is told" {
    const wanted = [_][2][]const u8{
        .{ "the ball hits the player", "ball" },
        .{ "a portal where the middle is black", "middle black" },
        .{ "a fire with a blue core", "blue core" },
        .{ "an explosion in red and blue", "blue" },
        .{ "a puff of dust every 2 seconds", "every 2 seconds" },
        .{ "a portal that repeats 3 times", "repeats 3 times" },
        .{ "a torch on a stone wall", "stone wall" },
        .{ "a red and blue fire", "blue" },
        .{ "dust that casts shadows", "casts shadows" },
        // How something is that another file has, which this one plays.
        .{ "a meteor with a huge shockwave", "huge" },
        .{ "fireworks with blue glitter", "blue" },
        .{ "a meteor without smoke", "smoke" },
        .{ "silent fireworks", "silent" },
        // One small thing in the middle of the rain.
        .{ "heavy rain with bright lightning", "bright lightning" },
    };
    var wrong: usize = 0;
    for (wanted) |pair| {
        var made = try make(pair[0]);
        defer made.deinit();
        if (std.mem.eql(u8, made.heard.unused, pair[1])) continue;
        std.debug.print("\"{s}\": told is \"{s}\", not \"{s}\"\n", .{ pair[0], made.heard.unused, pair[1] });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // And what the place is like does not make the effect so.
    var plain = try make("a torch on a red wall");
    defer plain.deinit();
    var why: format.Diag = .{};
    const torch = try format.parse(plain.arena.allocator(), ready.find("torch").?.text, &why);
    try testing.expectEqualStrings(try format.stringify(plain.arena.allocator(), torch), try format.stringify(plain.arena.allocator(), plain.definition));
}

/// The colour of `gradient` that is the farthest from grey, of nine.
fn mostVivid(gradient: *const curve.Gradient) curve.Color {
    var best: curve.Color = @splat(0);
    var most: f32 = -1;
    for (0..9) |index| {
        const color = gradient.sample(@as(f32, @floatFromInt(index)) / 8);
        const vivid = (@max(color[0], @max(color[1], color[2])) - @min(color[0], @min(color[1], color[2]))) * color[3];
        if (vivid > most) best = color;
        most = @max(most, vivid);
    }
    return best;
}

test "effects: flames of another colour have it in their heat, whatever effect they are part of" {
    var wrong: usize = 0;
    for ([_][]const u8{
        "a torch with blue flames",
        "a bonfire with blue flames",
        "a campfire with blue flames",
        "a fireball with blue flames",
        "an aura with blue flames",
        "a meteor with blue flames",
        "a shield with blue flames",
        "a portal with blue fire",
        "an explosion with blue fire",
    }) |sentence| {
        var made = try make(sentence);
        defer made.deinit();
        var count: usize = 0;
        for (made.definition.emitters) |*emitter| {
            const heat = &(emitter.heat orelse continue);
            count += 1;
            const color = mostVivid(heat);
            if (color[2] > 2 * color[0]) continue;
            std.debug.print("\"{s}\": `{s}` burns {any}\n", .{ sentence, emitter.name.slice(), color });
            wrong += 1;
        }
        for (made.definition.fluids) |*fluid| {
            const color = mostVivid(&fluid.flame);
            if (color[2] > 2 * color[0]) continue;
            std.debug.print("\"{s}\": the fluid `{s}` burns {any}\n", .{ sentence, fluid.name.slice(), color });
            wrong += 1;
        }
        if (count > 0) continue;
        std.debug.print("\"{s}\" has no flames\n", .{sentence});
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: from one colour to another, what is born in the one grows old in the other" {
    var portal = try make("a portal that goes from blue to red");
    defer portal.deinit();
    for ([_][]const u8{ "whirl", "ring", "sparks" }) |name| {
        const color = &(try emitterOf(portal.definition, name)).color;
        const young = color.sample(0.25);
        const old = color.sample(0.85);
        errdefer std.debug.print("{s}: {any}, then {any}\n", .{ name, young, old });
        try testing.expect(young[2] > young[0]);
        try testing.expect(old[0] > old[2]);
    }
    // Its lamp burns on, and would jump at the end of each turn.
    const lamp = &portal.definition.lights[0].color;
    try testing.expectEqual(lamp.sample(0.05), lamp.sample(0.95));
    try testing.expectEqualStrings("", portal.heard.unused);
    // A flame is hot at first and cools down: the other way along its heat.
    var fire = try make("a fire that turns from blue to red");
    defer fire.deinit();
    const heat = &(try emitterOf(fire.definition, "flames")).heat.?;
    const hot = heat.sample(0.9);
    const cool = heat.sample(0.3);
    errdefer std.debug.print("hot {any}, cool {any}\n", .{ hot, cool });
    try testing.expect(hot[2] > hot[0]);
    try testing.expect(cool[0] > cool[2]);
    // Rain has no colour setting, and still.
    var rain = try make("rain that goes from green to red");
    defer rain.deinit();
    const drop = &(try emitterOf(rain.definition, "drops")).color;
    try testing.expect(drop.sample(0.1)[1] > drop.sample(0.1)[0]);
    try testing.expect(drop.sample(0.9)[0] > drop.sample(0.9)[1]);
    try testing.expectEqualStrings("", rain.heard.unused);
}

test "effects: black fire is dark, blue rain is blue, and dark smoke leaves the fire as it is" {
    var black = try make("black fire");
    defer black.deinit();
    for (0..9) |index| {
        const along = @as(f32, @floatFromInt(index)) / 8;
        for ([_]curve.Color{ (try emitterOf(black.definition, "flames")).heat.?.sample(along), black.definition.lights[0].color.sample(along) }) |color| {
            errdefer std.debug.print("at {d}: {any}\n", .{ along, color });
            try testing.expect(@max(color[0], @max(color[1], color[2])) < 0.12);
        }
    }
    for ([_][]const u8{ "blue rain", "blue snow", "blue confetti" }) |sentence| {
        var blue = try make(sentence);
        defer blue.deinit();
        for (blue.definition.emitters) |*emitter| {
            const color = emitter.color.sample(0.5);
            errdefer std.debug.print("\"{s}\": `{s}` is {any}\n", .{ sentence, emitter.name.slice(), color });
            try testing.expect(color[2] > 1.5 * color[0]);
        }
        try testing.expectEqualStrings("", blue.heard.unused);
    }
    var dark = try make("a campfire with dark smoke");
    defer dark.deinit();
    var why: format.Diag = .{};
    const plain = try format.parse(dark.arena.allocator(), ready.find("fire").?.text, &why);
    try testing.expect((try emitterOf(dark.definition, "flames")).heat.?.eql(&(try emitterOf(plain, "flames")).heat.?));
    const before = (try emitterOf(plain, "smoke")).color.sample(0.5);
    const after = (try emitterOf(dark.definition, "smoke")).color.sample(0.5);
    try testing.expect(after[0] < 0.5 * before[0] and after[2] < 0.5 * before[2]);
}

test "effects: so many times as fast, as large and as much of it" {
    var plain = try make("a fire");
    defer plain.deinit();
    const smoke = (try emitterOf(plain.definition, "smoke")).rate;
    const Case = struct { sentence: []const u8, speed: f32 = 1, size: f32 = 1, smoke: f32 = 1 };
    var wrong: usize = 0;
    for ([_]Case{
        .{ .sentence = "a fire 3 times faster", .speed = 3 },
        .{ .sentence = "a fire at half speed", .speed = 0.5 },
        .{ .sentence = "a fire 2 times slower", .speed = 0.5 },
        .{ .sentence = "a slow motion fire", .speed = 0.35 },
        .{ .sentence = "a fire that is twice as big", .size = 2 },
        .{ .sentence = "a fire with half the smoke", .smoke = 0.5 },
        .{ .sentence = "a fire with twice as much smoke", .smoke = 2 },
        .{ .sentence = "a fire with less smoke", .smoke = 0.6 },
        .{ .sentence = "a fire with hardly any smoke", .smoke = 0.45 },
        .{ .sentence = "a fire with lots of smoke", .smoke = 1.8 },
    }) |case| {
        var made = try make(case.sentence);
        defer made.deinit();
        const rate = (try emitterOf(made.definition, "smoke")).rate / smoke;
        if (near(made.definition.speed, case.speed) and near(made.definition.size, case.size) and near(rate, case.smoke) and made.heard.unused.len == 0) continue;
        std.debug.print("\"{s}\": {d} times as fast, {d} times as large, {d} times the smoke; unused \"{s}\"\n", .{ case.sentence, made.definition.speed, made.definition.size, rate, made.heard.unused });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // "less" turns what comes after it round.
    var dim = try make("a less bright fire");
    defer dim.deinit();
    var bright = try make("a bright fire");
    defer bright.deinit();
    try testing.expect(dim.definition.lights[0].strength < plain.definition.lights[0].strength);
    try testing.expect(bright.definition.lights[0].strength > plain.definition.lights[0].strength);
}

test "effects: a million times as much is as much as a file may have" {
    // (`make` reads each of them back.)
    var fire = try make("a fire with 1000000 times the smoke");
    defer fire.deinit();
    try testing.expectEqual(definition_mod.Emitter.info.rate.most, (try emitterOf(fire.definition, "smoke")).rate);
    var blast = try make("an explosion with 1000000 times the sparks");
    defer blast.deinit();
    const burst = (try emitterOf(blast.definition, "sparks")).burst;
    try testing.expectEqual(definition_mod.Emitter.info.burst.most, burst.low);
    try testing.expectEqual(definition_mod.Emitter.info.burst.most, burst.high);
    // Nobody has to write a million for that.
    var quake = try make("an explosion with 20 times the shake");
    defer quake.deinit();
    try testing.expectEqual(definition_mod.Shake.info.strength.most, quake.definition.shakes[0].strength);
}

fn near(left: f32, right: f32) bool {
    return @abs(left - right) < 0.02 * right;
}

test "effects: its light casts shadows when a sentence says so" {
    var torch = try make("a torch that casts shadows");
    defer torch.deinit();
    for (torch.definition.lights) |*light| try testing.expect(light.shadows);
    try testing.expectEqualStrings("", torch.heard.unused);
    // And is as orange as before.
    const own = torch.definition.settings[settings.indexOf(torch.definition, "color").?].color.?;
    try testing.expect(own[0] > 4 * own[2]);
}

test "effects: what comes of any sentence can be read again, and is the same then" {
    const amounts = [_][]const u8{ "", "", "", "small", "huge", "thick", "faint", "fast", "slow", "dark", "pale", "very bright", "less bright", "blinding", "tiny" };
    const colors = [_][]const u8{ "", "", "red", "blue", "green", "purple", "orange", "black", "white", "cyan", "gold", "brown", "icy", "toxic", "#ff00aa", "grey", "dark blue" };
    const ends = [_][]const u8{ "", "", "", " for 3 seconds", " that never stops", " once", " from blue to red", " in slow motion", " 5 times faster", " twice as big", " every 2 seconds", " that casts shadows", " on a stone wall", " when it hits the ground", ", rising", " half the smoke" };
    var dice = std.Random.DefaultPrng.init(20);
    const random = dice.random();
    const pick = struct {
        fn of(from: std.Random, list: []const []const u8) []const u8 {
            return list[from.uintLessThan(usize, list.len)];
        }
    }.of;
    // What it is called, every one of the forty, and what it has besides:
    // any two of the words for that.
    var wrong: usize = 0;
    for (0..320) |turn| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var line: std.Io.Writer.Allocating = .init(allocator);
        var names = std.mem.tokenizeScalar(u8, ready.all[turn % ready.all.len].words.names, ' ');
        try line.writer.print("a {s} {s} {s}", .{ pick(random, &amounts), pick(random, &colors), names.next().? });
        for ([_][]const u8{ " with", " and" }) |join| {
            if (random.uintLessThan(u32, 4) == 0) break;
            const row = &tables.extras[random.uintLessThan(usize, tables.extras.len)];
            var each = std.mem.tokenizeScalar(u8, row.words, ' ');
            try line.writer.print("{s} {s} {s} {s}", .{ join, pick(random, &amounts), pick(random, &colors), each.next().? });
        }
        if (random.boolean()) try line.writer.print(" without {s}", .{pick(random, &.{ "smoke", "light", "sparks", "sound", "flames", "shake" })});
        try line.writer.writeAll(pick(random, &ends));
        const sentence = line.written();
        errdefer std.debug.print("\"{s}\"\n", .{sentence});
        var heard = try words.read(allocator, sentence);
        const like = heard.like orelse return error.NothingNear;
        var why: format.Diag = .{};
        const definition = try format.parse(allocator, ready.find(like).?.text, &why);
        _ = try words.apply(allocator, definition, &heard, like);
        const text = try format.stringify(allocator, definition);
        const again = format.parse(allocator, text, &why) catch {
            std.debug.print("\"{s}\", from {s}, makes a file that cannot be read: {s}\n", .{ sentence, like, why.message() });
            wrong += 1;
            continue;
        };
        try testing.expectEqualStrings(text, try format.stringify(allocator, again));
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: the sentences that once made files nobody could read" {
    for ([_][]const u8{
        "fire and lightning",
        "a fire portal",
        "a shield with flames",
        "a magic spell with fire",
        "a campfire with thick black smoke",
        "a red explosion with blue sparks",
    }) |sentence| {
        var made = try make(sentence);
        made.deinit();
    }
    var wrong: usize = 0;
    for ([_][]const u8{ "a torch with {s} flames", "a bonfire with {s} flames", "a campfire with {s} flames", "an explosion with {s} fire", "a {s} plume" }) |shape| {
        for ([_][]const u8{ "blue", "green", "red", "purple", "gold", "orange", "cyan", "black", "white", "grey", "navy" }) |color| {
            const sentence = try std.mem.replaceOwned(u8, testing.allocator, shape, "{s}", color);
            defer testing.allocator.free(sentence);
            // (`make` says what is wrong.)
            var made = make(sentence) catch {
                wrong += 1;
                continue;
            };
            defer made.deinit();
            // As bright as flames are, not as much as a file can say.
            for (made.definition.emitters) |*emitter| if (emitter.heat) |*heat| for (heat.slice()) |*key| {
                errdefer std.debug.print("\"{s}\": `{s}` burns {any}\n", .{ sentence, emitter.name.slice(), key.color });
                try testing.expect(@max(key.color[0], @max(key.color[1], key.color[2])) < 4);
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: everything a sentence can add is a part of a ready effect" {
    for (&tables.extras) |*row| for ([_][]const u8{ row.from, row.soon }) |from| {
        if (from.len == 0) continue;
        const source = ready.find(from) orelse {
            std.debug.print("{s} comes from `{s}`, which is no ready effect\n", .{ row.words, from });
            return error.NoSuchEffect;
        };
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var why: format.Diag = .{};
        const definition = try format.parse(arena.allocator(), source.text, &why);
        var found = false;
        inline for (definition_mod.part_lists) |list| for (@field(definition, list)) |*part| {
            found = found or part.name.eql(row.parts);
        };
        if (!found) {
            std.debug.print("`{s}` has no part called {s}\n", .{ from, row.parts });
            return error.NoSuchPart;
        }
    };
    for (&tables.colors) |*row| try testing.expect(curve.parseHex(row.color) != null);
    for (&tables.extras) |*row| try testing.expect(row.color.len == 0 or curve.parseHex(row.color) != null);
}

test "effects: a file's name is made of the words that say most" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try testing.expectEqualStrings("small_blue_fire", try words.nameFor(allocator, "a small blue fire with no smoke", "fire"));
    try testing.expectEqualStrings("ice_nova", try words.nameFor(allocator, "An ice nova!", "nova"));
    // It ends where all is said, and not before.
    try testing.expectEqualStrings("red_smoky_explosion", try words.nameFor(allocator, "a red and smoky explosion", "explosion"));
    try testing.expectEqualStrings("fire_lightning_portal", try words.nameFor(allocator, "a fire and lightning portal", "portal"));
    try testing.expectEqualStrings("fire", try words.nameFor(allocator, "Fire and lightning", "fire"));
    try testing.expectEqualStrings("explosion", try words.nameFor(allocator, "an explosion followed by thick black smoke", "explosion"));
    try testing.expectEqualStrings("small_portal", try words.nameFor(allocator, "a small portal surrounded by blue flames", "portal"));
    try testing.expectEqualStrings("purple_spell", try words.nameFor(allocator, "casting a purple spell", "magic"));
    try testing.expectEqualStrings("my_fire", try words.nameFor(allocator, "", "fire"));
    // Words of another alphabet are no file name.
    try testing.expectEqualStrings("my_fire", try words.nameFor(allocator, "огонь", "fire"));
}

test "effects: settings by name become the file's own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var why: format.Diag = .{};
    const definition = try format.parse(arena.allocator(), ready.find("fire").?.text, &why);
    var named: [4]settings.Named = undefined;
    try words.settle(definition, try settings.parseText("size=2 color=#3388ff", &named, &why), &why);
    try testing.expectEqual(@as(f32, 2), definition.size);
    var buffer: [9]u8 = undefined;
    try testing.expectEqualStrings("#3388ff", curve.hexOf(definition.settings[settings.indexOf(definition, "color").?].color.?, &buffer).?);
    try testing.expectError(error.InvalidEffect, words.settle(definition, try settings.parseText("wetness=2", &named, &why), &why));
    try testing.expect(std.mem.find(u8, why.message(), "color") != null);
    // What no file can have is refused, not made to fit.
    for ([_][]const u8{ "size=-1", "size=0", "size=2000", "speed=0", "speed=-2", "speed=100", "strength=-1", "strength=100000", "seed=4", "size=#ff0000", "color=3" }) |text| {
        errdefer std.debug.print("{s}: \"{s}\"\n", .{ text, why.message() });
        const before = try format.stringify(arena.allocator(), definition);
        try testing.expectError(error.InvalidEffect, words.settle(definition, try settings.parseText(text, &named, &why), &why));
        try testing.expect(std.mem.find(u8, why.message(), text[0..std.mem.findScalar(u8, text, '=').?]) != null);
        try testing.expectEqualStrings(before, try format.stringify(arena.allocator(), definition));
    }
}
