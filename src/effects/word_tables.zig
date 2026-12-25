//! **The words a sentence is read with** (`sentence.zig`, `words.zig`):
//! colours and what is known by its colour, how large, how fast and how
//! strong, what joins one thing to another, and what an effect can have
//! besides. What a ready effect is called stands with it (`ready.zig`).
//!
//! A list is one string with spaces between its words; each stands for all
//! its shapes (smoke: smoky, smoking, smokes).

pub const Tint = struct { words: []const u8, color: []const u8 };

/// Colours by name.
pub const colors = [_]Tint{
    .{ .words = "red reddish scarlet ruby", .color = "#ff3322" },
    .{ .words = "crimson", .color = "#c8102e" },
    .{ .words = "orange", .color = "#ff8a1e" },
    .{ .words = "amber", .color = "#ffb030" },
    .{ .words = "yellow yellowish", .color = "#ffe14a" },
    .{ .words = "gold golden", .color = "#ffc83c" },
    .{ .words = "lime", .color = "#b4ff3c" },
    .{ .words = "green greenish", .color = "#3ee05a" },
    .{ .words = "emerald jade", .color = "#1fd488" },
    .{ .words = "teal turquoise", .color = "#22d0bc" },
    .{ .words = "cyan aqua", .color = "#40e0ff" },
    .{ .words = "blue bluish azure", .color = "#3a8bff" },
    .{ .words = "navy", .color = "#2040a0" },
    .{ .words = "indigo", .color = "#5a48ff" },
    .{ .words = "purple purplish", .color = "#9a4bff" },
    .{ .words = "violet amethyst", .color = "#8c5aff" },
    .{ .words = "lilac lavender", .color = "#c8a0ff" },
    .{ .words = "magenta fuchsia", .color = "#ff3cdc" },
    .{ .words = "pink pinkish", .color = "#ff7ac8" },
    .{ .words = "rose", .color = "#ff6a8a" },
    .{ .words = "white whitish", .color = "#ffffff" },
    .{ .words = "silver silvery", .color = "#c8d2e0" },
    .{ .words = "grey gray greyish grayish ash ashen", .color = "#8c9098" },
    .{ .words = "black", .color = black },
    .{ .words = "brown brownish", .color = "#8a5a34" },
};

pub const black = "#38373b";
/// Black of something that shines: with the light of the black above, a flame
/// is a pale grey one.
pub const black_light = "#120a1c";

/// Stuff that is known by its colour: "an ice nova" is a nova as pale and blue
/// as ice.
pub const tints = [_]Tint{
    .{ .words = "ice icy frost frosty frozen cold", .color = "#9fdcff" },
    .{ .words = "poison poisonous toxic acid venom venomous slime", .color = "#86f03c" },
    .{ .words = "blood bloody", .color = "#a00c12" },
    .{ .words = "shadow shadowy void cursed evil necrotic", .color = "#6a3ab8" },
    .{ .words = "holy divine sacred angelic heavenly", .color = "#ffe6a0" },
    .{ .words = "fiery", .color = "#ff8c1e" },
    .{ .words = "lava molten magma", .color = "#ff5a18" },
    .{ .words = "hell hellish infernal demonic", .color = "#ff2a14" },
    .{ .words = "ghost ghostly spirit spectral", .color = "#a8ffe0" },
    .{ .words = "electric electrical", .color = "#78c8ff" },
    .{ .words = "arcane mystic mystical", .color = "#a05aff" },
    .{ .words = "nature leafy", .color = "#7ae05a" },
    .{ .words = "water watery", .color = "#58b4ff" },
};

/// What turns the colour after it.
pub const darker = "dark darker deep";
pub const paler = "pale light pastel";
pub const brighter = "bright neon vivid soft";

pub const Amount = struct { words: []const u8, factor: f32 };

pub const sizes = [_]Amount{
    .{ .words = "tiny minuscule", .factor = 0.4 },
    .{ .words = "small little mini smaller", .factor = 0.65 },
    .{ .words = "big large bigger larger", .factor = 1.5 },
    .{ .words = "wide tall broad high wider taller broader higher", .factor = 1.3 },
    .{ .words = "huge giant massive", .factor = 2.4 },
    .{ .words = "enormous gigantic colossal", .factor = 3.2 },
};

pub const speeds = [_]Amount{
    .{ .words = "slowmotion", .factor = 0.35 },
    .{ .words = "slow slowly slower lazy lazily", .factor = 0.6 },
    .{ .words = "gentle gently calm calmly", .factor = 0.75 },
    .{ .words = "fast quick quickly swift faster quicker", .factor = 1.5 },
    .{ .words = "rapid rapidly furious frantic", .factor = 1.7 },
};

pub const strengths = [_]Amount{
    .{ .words = "faint sparse few", .factor = 0.45 },
    .{ .words = "weak thin light subtle less fewer weaker thinner lighter fainter", .factor = 0.6 },
    .{ .words = "soft softly dim softer dimmer", .factor = 0.75 },
    .{ .words = "strong powerful bright more stronger brighter", .factor = 1.5 },
    .{ .words = "thick heavy intense fierce violent lots lot many plenty thicker heavier", .factor = 1.8 },
    .{ .words = "dense blinding raging roaring", .factor = 2.2 },
};

/// Before one of the amounts: as much of it, and the other way round.
pub const stressed = "more much even way far";
pub const reversed = "less";

pub const Phrase = struct { said: []const u8, means: []const u8 };

/// What is said in several words, and the one word that says the same.
pub const phrases = [_]Phrase{
    .{ .said = "not too much", .means = "less" },
    .{ .said = "not too many", .means = "fewer" },
    .{ .said = "not so much", .means = "less" },
    .{ .said = "not so many", .means = "fewer" },
    .{ .said = "not a lot of", .means = "less" },
    .{ .said = "not much", .means = "less" },
    .{ .said = "not many", .means = "fewer" },
    .{ .said = "hardly any", .means = "few" },
    .{ .said = "barely any", .means = "few" },
    .{ .said = "almost no", .means = "few" },
    .{ .said = "slow motion", .means = "slowmotion" },
    .{ .said = "on fire", .means = "onfire" },
    // One colour, though the two are further apart than red and yellow.
    .{ .said = "blue green", .means = "teal" },
    .{ .said = "green blue", .means = "teal" },
    .{ .said = "bluish green", .means = "teal" },
    .{ .said = "greenish blue", .means = "teal" },
    .{ .said = "blow up", .means = "explode" },
    .{ .said = "blows up", .means = "explode" },
    .{ .said = "blowing up", .means = "explode" },
    .{ .said = "blown up", .means = "explode" },
    // Of the wind, and no blow.
    .{ .said = "wind blows", .means = "wind" },
    .{ .said = "blowing", .means = "flying" },
    .{ .said = "picks up", .means = "pickup" },
    .{ .said = "picked up", .means = "pickup" },
    .{ .said = "picking up", .means = "pickup" },
    .{ .said = "levels up", .means = "levelup" },
    .{ .said = "leveled up", .means = "levelup" },
    .{ .said = "leveling up", .means = "levelup" },
    .{ .said = "spell that heals", .means = "healing" },
    // The sign of healing, and not what comes "plus" the rest.
    .{ .said = "plus sign", .means = "crosses" },
    .{ .said = "plus signs", .means = "crosses" },
    .{ .said = "smoke grenade", .means = "smoke" },
    .{ .said = "smoke bomb", .means = "smoke" },
    .{ .said = "rocket trail", .means = "smoke" },
    .{ .said = "magic missile", .means = "magic" },
    .{ .said = "shotgun blast", .means = "gunshot" },
    // No shield of wood or steel, whatever hits it.
    .{ .said = "energy shield", .means = "forcefield" },
    .{ .said = "force shield", .means = "forcefield" },
    .{ .said = "magic shield", .means = "forcefield" },
    // They are no rune.
    .{ .said = "run", .means = "goes" },
    .{ .said = "runs", .means = "goes" },
    // And other ways to say what it has besides.
    .{ .said = "leaving", .means = "with" },
    .{ .said = "that leaves", .means = "with" },
    .{ .said = "casting", .means = "with" },
    .{ .said = "throwing", .means = "with" },
    .{ .said = "spitting", .means = "with" },
    .{ .said = "spewing", .means = "with" },
    .{ .said = "giving off", .means = "with" },
    .{ .said = "that gives off", .means = "with" },
    .{ .said = "surrounded by", .means = "with" },
    .{ .said = "followed by", .means = "with" },
    .{ .said = "covered in", .means = "with" },
    .{ .said = "wrapped in", .means = "with" },
    .{ .said = "turning into", .means = "with" },
    .{ .said = "ending in", .means = "with" },
    .{ .said = "full of", .means = "with" },
    .{ .said = "made of", .means = "with" },
    .{ .said = "made out of", .means = "with" },
    // More than one of them.
    .{ .said = "rain of fire", .means = "meteorshower" },
    .{ .said = "fire rain", .means = "meteorshower" },
    .{ .said = "raining fire", .means = "meteorshower" },
    .{ .said = "meteors", .means = "meteorshower" },
    .{ .said = "meteorites", .means = "meteorshower" },
    .{ .said = "asteroids", .means = "meteorshower" },
    .{ .said = "lands in the water", .means = "splash" },
    .{ .said = "lands in water", .means = "splash" },
    // It is the snow that flies apart, whatever it hits.
    .{ .said = "snowball hits", .means = "snowball" },
};

/// What stands before what something goes without; every "doesn't" as well.
pub const without = "no not without minus never dont doesnt isnt";

/// After these comes what it has or does.
pub const having = "with that which but plus as has having";

/// Between two of a kind.
pub const joins = "and or nor";

/// These are only as much as there is of something: "a storm of leaves".
pub const heaps = "cloud gas storm whirl";

/// So are these, of anything that does not burn: "an explosion of dust".
pub const blasts = "explosion blast";
pub const burns = "fire flame smoke lightning";

/// After these comes when it happens, and out of what.
pub const occasions = "when whenever while after before if during until from";

/// After these comes where it is.
pub const places = "where on onto upon in into inside within by beside near at against behind under underneath beneath below over above around between among across along through off outside";

/// Where the name of a file ends that is made from a sentence.
pub const links = having ++ " " ++ joins ++ " " ++ occasions ++ " where behind";

/// After "in" these say how it looks: "in a ring", "in bright colours".
pub const shapes = "ring circle spiral column pillar line row swirl burst shape pattern wave cone colour color tone";

/// What is hit only when one of these is there too; else it stands there.
pub const strikes = "hit hits hitting impact bullet bullets arrow arrows sword axe pickaxe hammer punch kick strike struck blow collision bump crash clash clang shatter smash break broken burst cut cuts cutting chop crack split ricochet splinter chips rubble shard debris";

/// Those of them that only come off: "an ice shield with shards" is no hit.
pub const pieces = "splinter chips rubble shard debris";

/// And after one of those these say what was hit: "an impact on stone".
pub const struck_on = "on onto upon into in against at";

/// Words that say nothing here.
pub const silent = "ground floor flying a an the of to toward towards for it its is are was were be been this these those like up upwards down downwards out then some any very really quite so we want wants need needs make makes making made me my your our you i can could should would will please have had effect effects vfx particle particles look looks looking looked kind sort style type game player players enemy enemies character characters person hero one ones thing things something everything anything camera there here also too just only let natural naturally goes going gets getting comes coming becomes becoming stays keeps last lasts lasting";

/// Words between a thing and what is said of it: "a few of the red sparks".
pub const fillers = "a an the of some any very really quite so then and its";

/// Which way the parts named after it go.
pub const upwards = "rising ascending";
pub const downwards = "falling descending";

/// It ends by itself; it goes on.
pub const once = "once single oneshot brief briefly";
pub const forever = "forever endless endlessly constant constantly continuous continuously loop looping looped permanent";

/// Kinds of parts by the words for them, beside what `extras` lends.
pub const kinds = "light glow lighting sound noise audio shake shaking tremble rumble mark stain scorch crater flash blur";

/// Something an effect can have besides: the words for it, and the parts of
/// which ready effect it is. One that is over within a second has the part of
/// that name from `soon`: a hit's sparks fly, a camp fire's drift. What is made
/// of it has its `color`: "a fire portal". What `bursts` comes all at once: the
/// ring of a portal, there all the time, is no shockwave.
pub const Extra = struct { words: []const u8, from: []const u8, soon: []const u8 = "", parts: []const u8, color: []const u8 = "", bursts: bool = false };

pub const extras = [_]Extra{
    .{ .words = "spark sparks ember embers cinders", .from = "fire", .soon = "hit_metal", .parts = "sparks" },
    .{ .words = "smoke fumes", .from = "fire", .soon = "lightning", .parts = "smoke" },
    .{ .words = "flame flames fire burning", .from = "fire", .soon = "fireball", .parts = "flames", .color = "#ff8c1e" },
    .{ .words = "lightning bolts arcs electricity", .from = "aura", .parts = "arcs", .color = "#80a8ff" },
    .{ .words = "debris rocks stones rubble chunks", .from = "explosion", .parts = "debris" },
    .{ .words = "shockwave wave ring", .from = "nova", .parts = "wave", .bursts = true },
    .{ .words = "stars glitter sparkle sparkles twinkle glints", .from = "magic", .parts = "sparkles" },
    .{ .words = "dust", .from = "dust", .parts = "puffs" },
    .{ .words = "leaves leaf petals", .from = "leaves", .parts = "leaves" },
    .{ .words = "runes rune signs glyphs", .from = "summon", .parts = "runes" },
    .{ .words = "circle sigil", .from = "summon", .parts = "circle" },
    .{ .words = "light glow", .from = "fire", .parts = "light" },
    .{ .words = "shake shaking tremble rumble", .from = "explosion", .parts = "shake" },
    .{ .words = "flash", .from = "explosion", .parts = "flash" },
    .{ .words = "scorch crater burnt", .from = "explosion", .parts = "scorch" },
    .{ .words = "bubbles", .from = "bubbles", .parts = "bubbles" },
    .{ .words = "shards crystals splinters", .from = "hit_ice", .parts = "shards" },
    .{ .words = "drops droplets", .from = "splash", .parts = "drops" },
};
