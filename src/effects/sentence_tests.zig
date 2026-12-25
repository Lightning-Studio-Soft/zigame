//! Which effect a sentence speaks of, and what it says with each of its words.
const std = @import("std");
const sentence_mod = @import("sentence.zig");

const testing = std.testing;

/// Every sentence and the ready effect it is about; "" is none.
fn expectTaken(wanted: []const [2][]const u8) !void {
    var wrong: usize = 0;
    for (wanted) |pair| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const heard = try sentence_mod.read(arena.allocator(), pair[0]);
        const like = heard.like orelse "";
        if (std.mem.eql(u8, like, pair[1])) continue;
        std.debug.print("\"{s}\" was taken for \"{s}\", not \"{s}\"\n", .{ pair[0], like, pair[1] });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: where a thing stands does not say what it is" {
    try expectTaken(&.{
        .{ "a torch on a stone wall", "torch" },
        .{ "a magic portal in a stone wall", "portal" },
        .{ "a burning tree", "fire" },
        .{ "fire on a wooden crate", "fire" },
        .{ "rain on a stone floor", "rain" },
        .{ "snow on the trees", "snow" },
        .{ "a campfire by the water", "fire" },
        .{ "a smoke trail behind a rocket", "smoke" },
        .{ "a dust trail behind the car", "dust" },
        .{ "a campfire on the beach at night", "fire" },
        .{ "a small fire inside a metal barrel", "fire" },
        .{ "an explosion in the snow", "explosion" },
        .{ "a portal in a storm", "portal" },
        .{ "a splash on a stone floor", "splash" },
        .{ "fireworks over the water", "fireworks" },
        .{ "lightning strikes a tree", "lightning" },
        .{ "a laser cutting through steel", "laser" },
        .{ "bubbles in a glass", "bubbles" },
        .{ "leaves falling from a tree", "leaves" },
        .{ "dust falling from the stone ceiling", "dust" },
        .{ "sparks from a campfire", "fire" },
    });
}

test "effects: what is struck is what it is" {
    try expectTaken(&.{
        .{ "a bullet hits a stone wall", "hit_stone" },
        .{ "a sword hits wood", "hit_wood" },
        .{ "an arrow strikes a tree", "hit_wood" },
        .{ "an axe chops into a tree", "hit_wood" },
        .{ "a hammer hits an iron door", "hit_metal" },
        .{ "a bullet impact on metal", "hit_metal" },
        .{ "an impact on stone", "hit_stone" },
        .{ "a pickaxe breaking rock", "hit_stone" },
        .{ "glass shatters", "hit_ice" },
        .{ "a rock falls into the water", "splash" },
        .{ "a crate smashed to splinters", "hit_wood" },
        .{ "an ice shard hits the wall", "hit_ice" },
        .{ "sparks when the sword hits the shield", "hit_metal" },
        .{ "the sword hits the shield", "hit_metal" },
        .{ "an arrow hits a wooden shield", "hit_wood" },
        .{ "a bullet hits the wall", "hit_stone" },
        .{ "a snowball hits a tree", "hit_ice" },
        .{ "a punch that lands", "hit" },
    });
}

test "effects: when nothing is called by its name, what happens says what it is" {
    try expectTaken(&.{
        .{ "the ball hits the player", "hit" },
        .{ "the car hits a fence", "hit" },
        .{ "a fireball hits the player", "fireball" },
        .{ "lightning hits the tower", "lightning" },
        .{ "the player wins", "confetti" },
        .{ "the player wins the match, fireworks everywhere", "fireworks" },
        .{ "the hero lands", "dust" },
        .{ "the hero lands with a shockwave", "nova" },
        .{ "a punch lands on the jaw", "hit" },
        .{ "the robot shoots", "muzzle" },
        .{ "the tank shoots", "muzzle" },
        .{ "the tank fires its cannon", "muzzle" },
        .{ "a gas tank explodes", "fuel_blast" },
        .{ "the ghost vanishes", "smoke" },
        .{ "the car disappears in a flash of lightning", "lightning" },
        .{ "a gust of wind", "leaves" },
        .{ "golden sparkles", "pickup" },
        .{ "a cold shower", "rain" },
        .{ "a shower of sparks", "hit_metal" },
        // When it happens is not what it is.
        .{ "a rainbow when the player wins", "" },
        // And several words may be one.
        .{ "the bridge blows up", "explosion" },
        .{ "the player levels up", "aura" },
        .{ "when the player picks up a key, a little golden sparkle", "pickup" },
        .{ "sand blowing in the wind", "dust" },
        .{ "a shooting star", "meteor" },
        .{ "meteors over the city", "meteor_shower" },
        // Where it stands is not what is struck.
        .{ "the hero lands on a wooden crate", "dust" },
        .{ "the hero lands in the water", "splash" },
        .{ "the hero jumps into the water", "splash" },
        .{ "golden sparkles on a stone wall", "pickup" },
        .{ "a red light on a wooden crate", "" },
        .{ "the hero runs through the forest", "" },
    });
}

test "effects: the last word before a \"with\" is what it is, and the first of two things" {
    try expectTaken(&.{
        .{ "a fire portal", "portal" },
        // Two words for fire are no more fire than one.
        .{ "a burning fire portal", "portal" },
        .{ "a burning portal of fire", "portal" },
        .{ "a fire flame slash", "slash" },
        .{ "a burning torch fire on a wall", "torch" },
        .{ "a shield with flames", "shield" },
        .{ "a magic spell with fire", "magic" },
        .{ "a frozen portal made of ice", "portal" },
        .{ "a shield made of ice", "shield" },
        .{ "a wall of fire", "fire" },
        .{ "an ice nova", "nova" },
        .{ "a magic missile", "magic" },
        .{ "an arrow hits an energy shield", "shield" },
        .{ "an airstrike", "explosion" },
        .{ "a shotgun blast", "muzzle" },
        .{ "a bullet tracer", "laser" },
        .{ "a revive spell", "heal" },
        .{ "a boiling pot", "bubbles" },
        .{ "a double jump puff", "dust" },
        // What comes off it makes no hit of it; a hit does.
        .{ "an ice nova with shards", "nova" },
        .{ "an ice shield with shards", "shield" },
        .{ "a stone portal with rubble", "portal" },
        .{ "a wooden shield with an arrow hit", "hit_wood" },
        .{ "ice breaks with shards flying", "hit_ice" },
        .{ "a sword trail", "slash" },
        .{ "a sword on fire", "fire" },
        .{ "fire and lightning", "fire" },
        .{ "smoke and fire", "smoke" },
        .{ "a portal, a ring of fire around it", "portal" },
        .{ "no explosion, just smoke", "smoke" },
        .{ "a ball of fire", "fireball" },
        .{ "an explosion under water", "explosion" },
        .{ "a black hole in space", "vortex" },
        .{ "new year's fireworks in many colours", "fireworks" },
        .{ "i want a realy big and scary dragon fire breath pls that is purple and has a lot of smoke and makes a loud roar", "fire" },
        .{ "healing effect for my paladin, golden light from above", "heal" },
        .{ "a healing spell", "heal" },
        .{ "a spell that heals the player", "heal" },
        .{ "a lightning spell", "lightning" },
        .{ "a fire spell", "magic" },
        .{ "an energy shield that glows green", "shield" },
        .{ "a dust cloud", "dust" },
        .{ "a smoke grenade", "smoke" },
        .{ "a rocket trail", "smoke" },
        .{ "a trail of magic dust behind the fairy", "magic" },
        // What stands before it says how it is, and is no second thing.
        .{ "a red and smoky explosion", "explosion" },
        .{ "a burning and smoking portal", "portal" },
        .{ "dust and leaves blowing in the wind", "dust" },
        .{ "the car explodes and burns", "explosion" },
        .{ "an explosion and then smoke", "explosion" },
        .{ "an explosion leaving a crater", "explosion" },
        .{ "a torch casting shadows", "torch" },
        .{ "a portal spewing flames", "portal" },
        // What it is made of is what it has, but a cloud of dust is dust.
        .{ "a shield of lightning", "shield" },
        .{ "an explosion of fire and smoke", "explosion" },
        .{ "an aura made of flames", "aura" },
        .{ "a cloud of dust", "dust" },
        .{ "an explosion of dust", "dust" },
        .{ "an explosion of blue sparks", "explosion" },
        .{ "an explosion of lightning", "explosion" },
        .{ "an explosion of rocks", "explosion" },
        .{ "a storm of leaves", "leaves" },
        .{ "a wave of fire", "fire" },
        .{ "a rain of fire", "meteor_shower" },
    });
}

test "effects: a word that only hints at an effect picks none, nor does one that is said of everything" {
    try expectTaken(&.{
        .{ "like the last one but bigger", "" },
        .{ "a red carpet", "" },
        .{ "something soft", "" },
        .{ "a warm welcome", "" },
        .{ "stars for my rating", "" },
        .{ "bigger", "" },
        .{ "one that is not too large", "" },
        .{ "ein blaues Feuer", "" },
        .{ "", "" },
        .{ "…", "" },
        .{ "no fire", "" },
        // Two of them do.
        .{ "swirling stars", "vortex" },
    });
}

test "effects: a name written wrongly is known again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "an expolsion", "explosion" },
        .{ "a purple firebal", "fireball" },
        .{ "Lightening!", "lightning" },
        .{ "a red carpet", "" },
        .{ "", "" },
    }) |pair| {
        const heard = try sentence_mod.read(arena.allocator(), pair[0]);
        try testing.expectEqual(@as(?[]const u8, null), heard.like);
        try testing.expectEqualStrings(pair[1], sentence_mod.meant(heard.words) orelse "");
    }
}

/// The words of `sentence` that say something, each with what it says: `has`
/// is a "+", `without` a "-", `place` an "@" and `occasion` a "~" before it.
fn rolesOf(arena: std.mem.Allocator, sentence: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const heard = try sentence_mod.read(arena, sentence);
    for (heard.words) |*word| {
        if (word.used) continue;
        if (out.written().len > 0) try out.writer.writeByte(' ');
        const mark = switch (word.role) {
            .is => "",
            .has => "+",
            .without => "-",
            .place => "@",
            .occasion => "~",
        };
        try out.writer.print("{s}{s}", .{ mark, word.text });
    }
    return out.written();
}

test "effects: each word of a sentence is what the effect is, has, goes without, or where and when it is" {
    const wanted = [_][2][]const u8{
        // A comma and a full stop end what it goes without.
        .{ "a campfire, no smoke, lots of sparks", "campfire -smoke +lots +sparks" },
        .{ "A blue fire without smoke. It has big sparks.", "blue fire -smoke +big +sparks" },
        .{ "a campfire without smoke, bright sparks", "campfire -smoke +bright +sparks" },
        // Unless they go on with it.
        .{ "a fire without smoke, sparks or sound", "fire -smoke -sparks -sound" },
        .{ "a fire with no smoke and sparks", "fire -smoke -sparks" },
        .{ "a fire with no smoke and a blue glow", "fire -smoke +blue +glow" },
        .{ "a fire that doesn't smoke or make sparks", "fire -smoke -sparks" },
        .{ "a fire that doesn’t smoke", "fire -smoke" },
        // Of the light of the day, and of a lamp.
        .{ "light snow at night", "light snow @night" },
        .{ "a torch with a light that flickers", "torch +light +flickers" },
        // Where it is, and in what.
        .{ "a portal where the middle is black", "portal @middle @black" },
        .{ "a torch on a red wall with blue flames", "torch @red @wall +blue +flames" },
        .{ "a campfire in a dark forest", "campfire @dark @forest" },
        .{ "a portal in a dark green swamp", "portal @dark @green @swamp" },
        .{ "snow on the trees and the rocks", "snow @trees @rocks" },
        .{ "a fire on a crate and lots of smoke", "fire @crate +lots +smoke" },
        .{ "an explosion in dark green", "explosion +dark +green" },
        .{ "an explosion in red, white and blue", "explosion +red +white +blue" },
        .{ "sparks in a circle", "sparks +circle" },
        .{ "a fire at half speed", "fire half speed" },
        // When it is.
        .{ "a small explosion when a huge blue robot falls over", "small explosion ~huge ~blue ~robot ~falls" },
        .{ "a fire when the lamp falls, with black smoke", "fire ~lamp ~falls +black +smoke" },
        .{ "steam from a pipe", "steam ~pipe" },
        .{ "a portal that goes from blue to red", "portal ~blue ~red" },
        // Several words that are one, and one that says another.
        .{ "a one shot ball of fire", "oneshot fireball" },
        .{ "a fire with hardly any smoke", "fire +few +smoke" },
        .{ "a slow motion explosion", "slowmotion explosion" },
        .{ "a fire that is not too much", "fire +less" },
        // Other ways to say "with".
        .{ "a shield of blue lightning", "shield +blue +lightning" },
        .{ "a portal surrounded by sparks", "portal +sparks" },
        .{ "an explosion followed by thick smoke", "explosion +thick +smoke" },
        .{ "an explosion, then black smoke", "explosion +black +smoke" },
        .{ "a red and smoky explosion", "red smoky explosion" },
        // More comes after a comma, a colon or a dash.
        .{ "a big, bright, red explosion with lots of smoke, sparks and debris", "big bright red explosion +lots +smoke +sparks +debris" },
        .{ "a dragon's fire breath, purple and huge", "dragon fire breath purple huge" },
        .{ "a portal: sparks in a ring", "portal +sparks +ring" },
        .{ "a fireball — blue, fast", "fireball +blue +fast" },
        .{ "“fire” and… blue", "fire +blue" },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var wrong: usize = 0;
    for (wanted) |pair| {
        const got = try rolesOf(arena.allocator(), pair[0]);
        if (std.mem.eql(u8, got, pair[1])) continue;
        std.debug.print("\"{s}\" is read as \"{s}\", not \"{s}\"\n", .{ pair[0], got, pair[1] });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "effects: any bytes at all are read, and a sentence without an end is cut" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dice = std.Random.DefaultPrng.init(11);
    const random = dice.random();
    const pieces = [_][]const u8{ "'", "\u{2019}", "\u{201c}", "\xe2\x80", "\xe2", "#", "#ff", "#33aaff", "1.", ".5", "fire", "of", "on", "in", "no", "and", ",", ".", " ", "'s", "\xff", "slow", "motion", "not", "too", "much" };
    for (0..2000) |_| {
        var text: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 14)) |_| {
            try text.appendSlice(arena.allocator(), pieces[random.uintLessThan(usize, pieces.len)]);
            if (random.boolean()) try text.append(arena.allocator(), ' ');
        }
        const heard = try sentence_mod.read(arena.allocator(), text.items);
        _ = sentence_mod.meant(heard.words);
        _ = arena.reset(.retain_capacity);
    }
    var long: std.Io.Writer.Allocating = .init(arena.allocator());
    try long.writer.splatBytesAll("fire ", 300);
    try long.writer.writeAll("with a trumpet.");
    const heard = try sentence_mod.read(arena.allocator(), long.written());
    try testing.expectEqual(@as(usize, 256), heard.words.len);
    try testing.expect(std.mem.startsWith(u8, heard.rest, "fire fire"));
    try testing.expect(std.mem.endsWith(u8, heard.rest, "with a trumpet"));
}
