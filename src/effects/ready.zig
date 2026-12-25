//! **The effects every project has** (docs/EFFECTS.md -> "The ready set"):
//! each one a file like any other, carried inside the engine. A project that
//! has a file of the same name plays its own.
const std = @import("std");

/// What a sentence calls an effect (`sentence.zig`): one string a list, with
/// spaces between the words.
pub const Words = struct {
    /// What it is.
    names: []const u8,
    /// What it is when nothing is called by its name: what happens, or a thing
    /// that goes with it. "The ball hits the player" is a hit, but "a fireball
    /// hits the player" is a fireball.
    loose: []const u8 = "",
    /// What it is only when something strikes it. Else an effect stands on it:
    /// "a bullet hits a stone wall", but "a torch on a stone wall".
    stuff: []const u8 = "",
    /// What only hints at it.
    hints: []const u8 = "",
};

pub const Ready = struct {
    name: []const u8,
    text: []const u8,
    words: Words,
};

fn of(comptime name: []const u8, words: Words) Ready {
    return .{ .name = name, .text = @embedFile("ready/" ++ name ++ ".effect.json"), .words = words };
}

/// Every one of them, in the order the docs list them.
pub const all = [_]Ready{
    // Fire, smoke and what blows up.
    of("fire", .{ .names = "fire flame campfire burning hearth brazier blaze ablaze onfire firestorm flamethrower thruster jetengine", .hints = "fiery warm hot" }),
    of("bonfire", .{ .names = "bonfire pyre wildfire inferno realistic simulated", .hints = "fire flames flowing big sparks" }),
    of("torch", .{ .names = "torch candle lantern sconce", .hints = "flame wall small" }),
    of("smoke", .{ .names = "smoke steam chimney fumes gas cloud fog mist vapour vapor", .loose = "exhaust vanish disappear", .hints = "column thick drifting rising puff" }),
    of("plume", .{ .names = "plume billows smoulders smokestack eruption volcano mushroomcloud", .hints = "smoke flowing realistic simulated" }),
    of("explosion", .{ .names = "explosion explode blast boom bang bomb grenade detonation missile nuke airstrike", .hints = "fiery burning big shakes shockwave" }),
    of("fuel_blast", .{ .names = "fuel gasoline petrol kerosene gastank fueltank tanker refinery", .loose = "tank", .hints = "explosion explode blast barrel fire ball realistic simulated" }),
    of("meteor", .{ .names = "meteor meteorite asteroid comet shootingstar fallingstar", .hints = "burning rock falls sky fire smoke explodes crashes spell" }),
    of("meteor_shower", .{ .names = "meteorshower bombardment", .hints = "shower burning rocks fall sky rain explode one after another" }),
    // Magic.
    of("magic", .{ .names = "magic spell cast wand enchant sorcery magicdust fairydust pixiedust stardust", .hints = "gathers charging burst glow stars hand palm orb arcane" }),
    of("heal", .{ .names = "heal healing cure restore bless regenerate health revive resurrect resurrection", .hints = "soft rising light spell magic potion" }),
    of("portal", .{ .names = "portal gate rift warp teleport wormhole stargate", .hints = "swirling opening spell magic" }),
    of("vortex", .{ .names = "vortex blackhole singularity galaxy maelstrom whirl whirlpool", .hints = "stars swirling spiral eye drawn pulls inwards swallows" }),
    of("aura", .{ .names = "aura power energy levelup charge powerup buff", .hints = "around glow rising" }),
    of("summon", .{ .names = "summon rune ritual glyph pentagram conjure sigil", .loose = "spawn respawn appear", .hints = "circle magic glowing spell" }),
    of("shield", .{ .names = "shield forcefield barrier ward protection dome bubbleshield", .hints = "around hexagons force field energy magic spell" }),
    of("nova", .{ .names = "nova shockwave pulse slam quake earthquake groundpound", .hints = "ring wave burst outwards spell" }),
    // What flies and what strikes.
    of("fireball", .{ .names = "fireball projectile firebolt", .hints = "flying tail trail burning comet" }),
    of("lightning", .{ .names = "lightning thunder thunderbolt thunderstorm storm", .hints = "strike bolt flash electric spell" }),
    of("laser", .{ .names = "laser beam ray deathray plasma tracer", .hints = "straight burning red" }),
    of("zap", .{ .names = "zap shock electric electricity arc chain tesla taser shortcircuit", .hints = "sparks jumps lightning" }),
    of("muzzle", .{ .names = "muzzle gunshot gunfire gun shotgun rifle pistol cannon turret shot", .loose = "shoots shooting", .hints = "flash weapon barrel tank fires" }),
    of("slash", .{ .names = "slash sword blade swing swipe katana claw cut", .hints = "weapon follows arc trail" }),
    // A hit, by what is hit.
    of("hit", .{ .names = "hit impact punch kick blow strike collision bump", .loose = "hits hitting struck", .hints = "flash star" }),
    of("hit_metal", .{ .names = "clash anvil clang", .stuff = "metal steel iron armor armour shield sparks", .hints = "hit hits hitting sword bullet cutting ricochet" }),
    of("hit_stone", .{ .names = "chips rubble", .stuff = "stone rock brick concrete", .hints = "hit hits hitting wall bullet sword cutting dust" }),
    of("hit_wood", .{ .names = "splinter", .stuff = "wood wooden crate tree plank barrel log shield", .hints = "hit hits hitting breaks axe arrow sword bullet cutting" }),
    of("hit_body", .{ .names = "blood body wound wounded flesh gore bleed bleeding", .hints = "hit hitting monster enemy sword bullet cutting" }),
    of("hit_ice", .{ .names = "shatter shard snowball", .stuff = "ice glass crystal frozen frost icicle", .hints = "hit hits breaks bursting" }),
    // The ground, water and the weather.
    of("splash", .{ .names = "splash plunge dive", .stuff = "water puddle", .hints = "wet falls into drops rings hit hits" }),
    of("dust", .{ .names = "dust skid footstep stomp dirt sand sandstorm", .loose = "land landing puff", .hints = "kicked ground heavy ring puff monster cloud" }),
    of("rain", .{ .names = "rain raining raindrop downpour drizzle monsoon", .loose = "shower", .hints = "heavy wet falling" }),
    of("snow", .{ .names = "snow snowfall snowing snowstorm blizzard flakes hail hailstorm winter", .hints = "falling gentle cold" }),
    of("leaves", .{ .names = "leaves leaf petals blossom autumn foliage", .loose = "wind gust breeze", .hints = "blowing falling" }),
    of("tornado", .{ .names = "tornado whirlwind cyclone twister hurricane dustdevil", .hints = "funnel dust turning" }),
    of("bubbles", .{ .names = "bubbles bubble soap foam fizz", .loose = "boil boiling", .hints = "rising water underwater" }),
    // A game's own: won, found, picked up.
    of("confetti", .{ .names = "confetti celebrate celebration party win victory", .loose = "wins won winner", .hints = "paper colours falling" }),
    of("fireworks", .{ .names = "fireworks firework", .loose = "rockets", .hints = "sky stars burst night climb" }),
    of("starburst", .{ .names = "starburst", .hints = "one single firework bursts flash shell stars glitter bang" }),
    of("pickup", .{ .names = "pickup collect coin item loot gem collected reward glint", .loose = "sparkle twinkle glitter shine treasure trophy", .hints = "stars quick" }),
};

pub fn find(name: []const u8) ?*const Ready {
    for (&all) |*ready| if (std.mem.eql(u8, ready.name, name)) return ready;
    return null;
}

test {
    _ = @import("ready_tests.zig");
}
