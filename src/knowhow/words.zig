//! **Words**: how a question and the engine's own text become the same terms
//! (`how_to`). Local and deterministic: an
//! identifier splits into its parts (`is_grounded`, `FollowCamera`), a word
//! loses its ending (`jumping`, `jumps`, `jump`), and a question's word also
//! stands for the words the engine uses for the same thing (`synonyms`).
const std = @import("std");

/// A term: the hash of a stemmed lower-case word.
pub const Term = u64;

/// Words that say nothing about what is wanted.
const stop_words = std.StaticStringMap(void).initComptime(.{
    .{"a"},     .{"about"}, .{"all"},    .{"also"},    .{"am"},      .{"an"},      .{"and"},       .{"any"},       .{"are"},
    .{"as"},    .{"at"},    .{"be"},     .{"been"},    .{"but"},     .{"by"},      .{"can"},       .{"could"},     .{"do"},
    .{"does"},  .{"each"},  .{"for"},    .{"from"},    .{"get"},     .{"gets"},    .{"give"},      .{"has"},       .{"have"},
    .{"how"},   .{"i"},     .{"if"},     .{"in"},      .{"into"},    .{"is"},      .{"it"},        .{"its"},       .{"let"},
    .{"like"},  .{"make"},  .{"makes"},  .{"making"},  .{"me"},      .{"my"},      .{"need"},      .{"needs"},     .{"of"},
    .{"on"},    .{"one"},   .{"or"},     .{"please"},  .{"should"},  .{"so"},      .{"some"},      .{"something"}, .{"that"},
    .{"the"},   .{"their"}, .{"them"},   .{"then"},    .{"there"},   .{"they"},    .{"thing"},     .{"things"},    .{"this"},
    .{"to"},    .{"use"},   .{"used"},   .{"uses"},    .{"using"},   .{"want"},    .{"wants"},     .{"way"},       .{"we"},
    .{"what"},  .{"when"},  .{"where"},  .{"which"},   .{"while"},   .{"who"},     .{"will"},      .{"with"},      .{"would"},
    .{"you"},   .{"your"},  .{"zigame"}, .{"engine"},  .{"feature"}, .{"support"}, .{"supported"}, .{"possible"},  .{"every"},
    .{"whole"}, .{"own"},   .{"via"},    .{"another"}, .{"between"}, .{"around"},  .{"once"},      .{"two"},       .{"three"},
    .{"lots"},  .{"fast"},  .{"run"},    .{"runs"},    .{"over"},    .{"right"},   .{"just"},      .{"game"},      .{"games"},
});

pub fn isStopWord(word: []const u8) bool {
    return stop_words.has(word);
}

/// Stop words of the API that say something in a question about zigame, once
/// nothing else in it does: "how do I make a game" is about making a game.
const weak_words = std.StaticStringMap(void).initComptime(.{
    .{"make"}, .{"makes"}, .{"making"}, .{"game"}, .{"games"}, .{"run"}, .{"runs"}, .{"need"}, .{"needs"},
});

pub fn isWeak(word: []const u8) bool {
    return weak_words.has(word);
}

/// And those that say something always: "all at once", "my own", "who made it".
const telling_words = std.StaticStringMap(void).initComptime(.{ .{"once"}, .{"own"}, .{"whole"}, .{"two"}, .{"three"}, .{"fast"}, .{"zigame"}, .{"who"} });

/// What people write around a question and nobody writes about a game.
const chat_words = [_][]const u8{
    "im",  "ive",   "id",     "cant",     "isnt", "wont", "whats", "wheres", "hows", "whos",   "lets", "t",    "s",   "m",   "re",  "ve",   "ll",       "isn",
    "won", "still", "really", "actually", "even", "ever", "hi",    "hello",  "hey",  "thanks", "ok",   "okay", "pls", "plz", "u",   "ur",   "anything", "why",
    "did", "was",   "were",   "not",      "too",  "very", "quite", "though", "us",   "our",    "he",   "she",  "him", "her", "his", "good", "other",    "instead",
};

/// Whether `word` only holds a question about zigame together.
pub fn isGrammar(word: []const u8) bool {
    if (stop_words.has(word)) return !weak_words.has(word) and !telling_words.has(word);
    return for (chat_words) |chat| {
        if (std.mem.eql(u8, chat, word)) break true;
    } else false;
}

/// Every word that only holds a question together, for a misspelt one
/// (`spelling.zig`).
pub fn grammarWords() []const []const u8 {
    return stop_words.keys();
}

/// Whether `word` only asks: "check if", "know whether", "see if".
pub fn isAskingWhether(word: []const u8, next: []const u8) bool {
    if (!std.mem.eql(u8, next, "if") and !std.mem.eql(u8, next, "whether")) return false;
    return for ([_][]const u8{ "check", "know", "see", "tell", "test", "find", "detect" }) |asks| {
        if (std.mem.eql(u8, word, asks)) break true;
    } else false;
}

/// The longest word kept; the rest of a longer run is dropped.
const max_word = 40;

/// Two words that are one thing, and the word they are read as: `bounced_light`
/// is no answer to who asks for bouncing balls, nor to who asks for a light.
const compounds = [_][3][]const u8{.{ "bounced", "light", "bouncedlight" }};

/// The words of `text`, one at a time, lower case: runs of letters and digits,
/// split again where a lower-case letter meets a capital (`FollowCamera`) and
/// between a word and the 2D or 3D it ends in (`Light2D` is `light` and `2d`).
/// A compound's two words are one.
pub const Tokens = struct {
    text: []const u8,
    at: usize = 0,
    buffer: [max_word]u8 = undefined,

    pub fn next(self: *Tokens) ?[]const u8 {
        const word = self.single() orelse return null;
        for (compounds) |compound| {
            if (word[0] != compound[0][0] or termOf(word) != termOf(compound[0])) continue;
            // The other one, right behind it or after one space, hyphen or underscore.
            var ahead = self.*;
            if (ahead.at < ahead.text.len and std.mem.indexOfScalar(u8, " -_", ahead.text[ahead.at]) != null) ahead.at += 1;
            if (ahead.at >= ahead.text.len or !std.ascii.isAlphanumeric(ahead.text[ahead.at])) continue;
            const other = ahead.single() orelse continue;
            if (termOf(other) != termOf(compound[1])) continue;
            self.at = ahead.at;
            return compound[2];
        }
        return word;
    }

    fn single(self: *Tokens) ?[]const u8 {
        while (self.at < self.text.len and !std.ascii.isAlphanumeric(self.text[self.at])) self.at += 1;
        if (self.at >= self.text.len) return null;
        const start = self.at;
        self.at += 1;
        while (self.at < self.text.len) : (self.at += 1) {
            const here = self.text[self.at];
            if (!std.ascii.isAlphanumeric(here)) break;
            const before = self.text[self.at - 1];
            if (std.ascii.isUpper(here) and (std.ascii.isLower(before) or
                (self.at + 1 < self.text.len and std.ascii.isUpper(before) and std.ascii.isLower(self.text[self.at + 1])))) break;
            if (std.ascii.isDigit(here) and std.ascii.isLower(before) and self.at + 1 < self.text.len and self.text[self.at + 1] == 'D') break;
        }
        const run = self.text[start..self.at];
        // "the player's" is the player: the `s` counted as a rare word, and whatever says
        // "the theme's" often enough was about everything of somebody's.
        if (std.mem.eql(u8, run, "s") and isAfterApostrophe(self.text[0..start])) return self.next();
        const kept = run[0..@min(run.len, max_word)];
        return std.ascii.lowerString(&self.buffer, kept);
    }

    fn isAfterApostrophe(before: []const u8) bool {
        const word = for ([_][]const u8{ "'", "’" }) |mark| {
            if (std.mem.endsWith(u8, before, mark)) break before[0 .. before.len - mark.len];
        } else return false;
        return word.len != 0 and std.ascii.isAlphanumeric(word[word.len - 1]);
    }
};

/// `word` (lower case) without its ending, written into `buffer`: plurals,
/// `-ing`, `-ed`, `-er`, a final `e`, a doubled last consonant, `y` as `i`. Crude on
/// purpose: both sides go through it, so it only has to agree with itself.
pub fn stem(buffer: *[max_word]u8, word: []const u8) []const u8 {
    const length = @min(word.len, max_word);
    @memcpy(buffer[0..length], word[0..length]);
    var out: []u8 = buffer[0..length];
    for (out) |char| {
        if (!std.ascii.isAlphabetic(char)) return out;
    }
    if (out.len > 4 and std.mem.endsWith(u8, out, "ies")) {
        out = out[0 .. out.len - 2];
    } else if (out.len > 4 and (std.mem.endsWith(u8, out, "sses") or std.mem.endsWith(u8, out, "xes") or std.mem.endsWith(u8, out, "shes") or std.mem.endsWith(u8, out, "ches"))) {
        out = out[0 .. out.len - 2];
    } else if (out.len > 3 and out[out.len - 1] == 's' and out[out.len - 2] != 's' and out[out.len - 2] != 'u' and out[out.len - 2] != 'i') {
        out = out[0 .. out.len - 1];
    }
    const cut_ing = out.len > 5 and std.mem.endsWith(u8, out, "ing");
    const cut_ed = out.len > 4 and std.mem.endsWith(u8, out, "ed") and !std.mem.endsWith(u8, out, "eed");
    if (cut_ing or cut_ed) {
        const shorter = out[0 .. out.len - @as(usize, if (cut_ing) 3 else 2)];
        if (hasVowel(shorter)) {
            out = undoubled(shorter);
        }
    }
    // `mover`, `spawner`, `shooter` are what moves, spawns and shoots.
    if (out.len > 4 and std.mem.endsWith(u8, out, "er") and !kept_endings.has(out) and hasVowel(out[0 .. out.len - 2])) {
        out = undoubled(out[0 .. out.len - 2]);
    }
    if (out.len > 3 and out[out.len - 1] == 'e') out = out[0 .. out.len - 1];
    if (out.len > 2 and out[out.len - 1] == 'y') out[out.len - 1] = 'i';
    return out;
}

/// Words whose `-er` is no ending: a `player` is not what plays a sound, a
/// `platformer` not a platform, a `trailer` no trail, a `harder` game is not
/// hard to learn, and how to make a thing `bigger` is not how big it is.
const kept_endings = std.StaticStringMap(void).initComptime(.{ .{"player"}, .{"platformer"}, .{"harder"}, .{"bigger"}, .{"trailer"} });

/// `spinn` as `spin`: the consonant doubled before an ending.
fn undoubled(word: []u8) []u8 {
    const last = word[word.len - 1];
    const doubled = word.len > 3 and last == word[word.len - 2] and last != 'l' and last != 's' and last != 'e' and last != 'o';
    return if (doubled) word[0 .. word.len - 1] else word;
}

fn hasVowel(word: []const u8) bool {
    return std.mem.indexOfAny(u8, word, "aeiouy") != null;
}

/// The term of one lower-case word.
pub fn termOf(word: []const u8) Term {
    var buffer: [max_word]u8 = undefined;
    return std.hash.Wyhash.hash(0, stem(&buffer, word));
}

/// One row: a word a person or an agent asks with, and the words the engine
/// writes for it. One direction only: what the question says on the left.
pub const Synonym = struct { []const u8, []const u8 };

/// From the questions agents really asked of the guides (the Lamplighter,
/// Afterimage and fox runs of 2026-11 and 2026-12: 412 searches and reads,
/// 42 `get_schema` calls) and the plain words a person builds a game with.
/// Left: one word, as asked. Right: words of the engine, not phrases, the
/// closest first (it counts for more). A left side of two words is the phrase.
pub const synonyms = [_]Synonym{
    .{ "bullet hole", "decal" },
    .{ "god rays", "god shafts air environment shines fog" },
    .{ "slow motion", "scale slow" },
    .{ "health bar", "bar health" },
    .{ "frame rate", "performance frame" },
    .{ "takes up", "holds" },
    .{ "much memory", "memory holds" },
    .{ "memory leak", "memory leak grew" },
    .{ "how fast", "bench performance frame" },
    .{ "top down", "topdown orthographic follow" },
    .{ "rag doll", "ragdoll" },
    .{ "split screen", "viewport split camera" },
    .{ "hit stop", "hitstop" },
    .{ "game over", "lives screen death" },
    .{ "high score", "levels score progress" },
    .{ "main menu", "screen button menu" },
    .{ "cut scene", "film shot" },
    .{ "another model", "borrow clips" },
    .{ "another character", "borrow clips" },
    .{ "retarget", "borrow clips" },
    .{ "pressure plate", "switch trigger" },
    .{ "color blind", "colorblind deutan colours" },
    .{ "colour blind", "colorblind deutan colours" },
    .{ "one hand", "hand accessibility option" },
    .{ "which button", "prompt device" },
    .{ "different buttons", "context action" },
    .{ "global illumination", "environment bouncedlight" },
    .{ "indirect light", "environment bouncedlight" },
    .{ "realistic light", "environment bouncedlight" },
    .{ "light bounce", "environment bouncedlight" },
    .{ "light map", "environment bouncedlight" },
    .{ "ray tracing", "environment bouncedlight" },
    .{ "too bright", "environment bouncedlight exposure" },
    .{ "near", "enter trigger radius proximity within inside distance" },
    .{ "nearby", "enter trigger radius within inside" },
    .{ "close", "enter radius within" },
    .{ "approach", "enter trigger radius within" },
    .{ "walks", "enter move" },
    .{ "touch", "overlap collision enter trigger" },
    .{ "collide", "collision collider touch" },
    .{ "hitbox", "hitbox collider" },
    .{ "gate", "door" },
    .{ "lock", "door switch" },
    .{ "lever", "switch" },
    .{ "button", "button switch" },
    .{ "plate", "switch trigger" },
    .{ "elevator", "mover platform" },
    .{ "lift", "mover platform" },
    .{ "platform", "mover platform" },
    .{ "patrol", "waypoint mover path" },
    .{ "waypoint", "mover points path" },
    .{ "coin", "collectible pickup" },
    .{ "coins", "collectible pickup" },
    .{ "pickup", "collectible pickup" },
    .{ "collect", "collectible collect pickup" },
    .{ "item", "collectible pickup" },
    .{ "score", "variable variables counter score" },
    .{ "counter", "variable label counter" },
    .{ "count", "variable counter" },
    .{ "lives", "health variable respawn lives" },
    .{ "hp", "health" },
    .{ "life", "health lives lifetime" },
    .{ "kill", "damage destroy death kill" },
    .{ "die", "death health respawn" },
    .{ "dies", "death health respawn" },
    .{ "dead", "death" },
    .{ "hurt", "damage hit" },
    .{ "lava", "damage" },
    .{ "fall", "hitbox damage respawn" },
    .{ "pit", "hitbox damage respawn" },
    .{ "bullet", "projectile shooter" },
    .{ "bullets", "projectile shooter" },
    .{ "shoot", "shooter projectile fire" },
    .{ "gun", "shooter projectile" },
    .{ "variable", "vars" },
    .{ "variables", "vars" },
    .{ "hole", "decal dig breakable" },
    .{ "mark", "decal" },
    .{ "graffiti", "decal" },
    .{ "blood", "effect decal particle" },
    .{ "wave", "spawner waves wave" },
    .{ "copies", "spawner burst copies" },
    .{ "duplicates", "spawner burst copies" },
    .{ "horde", "crowd crowds" },
    .{ "swarm", "crowd crowds" },
    .{ "npc", "enemy" },
    .{ "hud", "hud label screen" },
    .{ "object", "entity mesh material" },
    .{ "color", "material tint" },
    .{ "colour", "color material tint" },
    .{ "text", "text label" },
    .{ "caption", "text label" },
    .{ "nametag", "label world" },
    .{ "menu", "screen button menu" },
    .{ "ui", "ui screen widget" },
    .{ "healthbar", "bar health" },
    .{ "icon", "image texture" },
    // The game's own, and not those of a widget.
    .{ "game title", "settings window" },
    .{ "game name", "settings window metadata" },
    .{ "game icon", "settings metadata" },
    .{ "player color", "material tint" },
    .{ "confirm", "ask question" },
    .{ "confirmation", "ask question" },
    .{ "sure", "ask question" },
    .{ "dialog", "ask question screen" },
    .{ "inventory", "bag items grid" },
    .{ "slide", "motion slide" },
    .{ "picture", "image texture screenshot" },
    .{ "slow", "slow scale" },
    .{ "slowmo", "time scale" },
    .{ "slowdown", "time scale" },
    .{ "freeze", "pause hitstop scale" },
    .{ "frozen", "pause paused hitstop" },
    .{ "wait", "wait after timer" },
    .{ "delay", "after wait timer delay" },
    .{ "later", "after timer" },
    .{ "repeat", "every loop timer" },
    .{ "clock", "time elapsed timer" },
    .{ "time", "time elapsed" },
    .{ "sound", "sound audio" },
    .{ "sounds", "sound audio" },
    .{ "noise", "sound audio noise" },
    .{ "sfx", "sound audio sfx" },
    .{ "song", "music" },
    .{ "volume", "volume bus" },
    .{ "mute", "volume bus" },
    .{ "muffled", "occlusion muffled cutoff" },
    .{ "footstep", "sound audio impact" },
    .{ "ambient", "ambient looping" },
    .{ "ambience", "audio looping reverb" },
    .{ "vibrate", "rumble" },
    .{ "vibration", "rumble" },
    .{ "haptic", "rumble" },
    .{ "haptics", "rumble" },
    .{ "gamepad", "controller gamepad" },
    .{ "joystick", "controller gamepad" },
    .{ "keyboard", "key input action" },
    .{ "key", "key input action" },
    .{ "press", "pressed press input action" },
    .{ "ray", "raycast ray" },
    .{ "raycast", "raycast" },
    .{ "linecast", "raycast" },
    .{ "grounded", "grounded ground" },
    .{ "floor", "ground grounded" },
    .{ "airborne", "grounded ground" },
    .{ "air", "grounded air" },
    .{ "speed", "speed velocity" },
    .{ "push", "impulse force push" },
    .{ "knockback", "impulse knockback pushback" },
    .{ "throw", "impulse velocity grab" },
    .{ "explosion", "effect impulse burst overlap breakable" },
    .{ "explode", "effect impulse burst overlap breakable" },
    .{ "warp", "teleport" },
    .{ "portal", "teleport" },
    .{ "child", "children child parent" },
    .{ "parent", "parent children" },
    .{ "clone", "duplicate instantiate spawn prefab" },
    .{ "copy", "duplicate copy" },
    .{ "create", "spawn create" },
    .{ "instantiate", "prefab instantiate spawn" },
    .{ "delete", "destroy remove" },
    .{ "remove", "destroy remove" },
    .{ "despawn", "destroy lifetime" },
    .{ "disappear", "destroy lifetime visible" },
    .{ "shake", "shake" },
    .{ "screenshake", "shake camera" },
    .{ "flash", "flash hitflash" },
    .{ "blink", "flash visible" },
    .{ "juice", "effect particle shake flash hitstop" },
    .{ "spark", "effect particle burst" },
    .{ "sparks", "effect particle burst" },
    .{ "smoke", "effect particle" },
    .{ "dust", "effect particle burst" },
    .{ "fire", "effect particle fire shooter" },
    .{ "embers", "effect particle" },
    // The sky's own rain and snow come first, one cloud's is an effect.
    .{ "rain", "particle weather rain" },
    .{ "snow", "particle weather snow" },
    .{ "storm", "weather storm" },
    .{ "thunder", "weather storm" },
    .{ "lightning", "effect weather storm" },
    .{ "clouds", "clouds weather cloudy" },
    .{ "wet", "weather wetness" },
    .{ "puddle", "weather wetness" },
    .{ "wind trees", "weather wind" },
    .{ "grass wind", "weather wind" },
    .{ "gust", "weather wind" },
    .{ "windy", "weather wind" },
    .{ "blizzard", "weather snow" },
    .{ "sandstorm", "weather sandstorm" },
    .{ "overcast", "weather clouds" },
    .{ "vfx", "effect particle" },
    .{ "trail", "effect particle" },
    .{ "campfire", "effect fire" },
    .{ "flame", "effect fire particle" },
    .{ "spell", "effect magic" },
    .{ "magic", "effect" },
    .{ "glow", "emissive bloom glow" },
    .{ "glowing", "bloom emissive glow" },
    .{ "bright", "exposure intensity emissive" },
    .{ "shiny", "metallic roughness reflection" },
    .{ "transparent", "alpha opacity translucent" },
    .{ "translucent", "alpha" },
    .{ "fade", "fade alpha" },
    .{ "cartoon", "toon outline stylized" },
    .{ "cel", "toon outline" },
    .{ "sky", "environment sky" },
    .{ "skybox", "environment sky" },
    .{ "fog", "environment fog" },
    .{ "mist", "environment fog" },
    .{ "sunset", "environment preset atmosphere dusk" },
    .{ "sunrise", "environment preset atmosphere dawn" },
    .{ "dusk", "environment atmosphere dusk" },
    .{ "dawn", "environment atmosphere dawn" },
    .{ "godrays", "god rays environment air shines" },
    .{ "shaft", "environment air shines shaft" },
    .{ "volumetric", "environment air fog volume" },
    .{ "valley", "environment air fog haze" },
    .{ "night", "environment preset night" },
    .{ "daylight", "environment sun light" },
    .{ "lightmap", "environment bouncedlight" },
    .{ "bouncedlight", "environment" },
    .{ "lamps night", "lamp nightlight dusk" },
    .{ "lamp", "light" },
    .{ "lantern", "light" },
    .{ "torch", "effect light particle" },
    .{ "lights", "light lights" },
    .{ "shadow", "shadow" },
    .{ "dof", "depth field" },
    .{ "blur", "blur depth field" },
    .{ "animation", "animation animator clip" },
    .{ "animations", "animation animator clip" },
    .{ "animate", "animation animator clip" },
    .{ "walkcycle", "animator clip" },
    .{ "clip", "clip animator" },
    .{ "bone", "bone attachment" },
    .{ "hand", "bone attachment grab" },
    .{ "attach", "attachment bone parent" },
    .{ "skeleton", "bone animator skin" },
    .{ "rig", "rig bone skin" },
    .{ "limp", "ragdoll limp" },
    .{ "blend", "blend blendtree crossfade" },
    .{ "rotate", "rotation spinner rotate" },
    .{ "spin", "spinner rotation" },
    .{ "turn", "rotation rotate" },
    .{ "tile", "tilemap tile" },
    .{ "tiles", "tilemap tile" },
    .{ "grid", "tilemap grid" },
    .{ "spritesheet", "sprite animator columns" },
    .{ "flipbook", "sprite animator" },
    .{ "isometric", "orthographic camera" },
    .{ "zoom", "fov zoom distance orthographic" },
    .{ "follow", "chase" },
    .{ "thirdperson", "camera third person" },
    .{ "terrain", "terrain heightmap" },
    .{ "heightmap", "terrain heightmap" },
    .{ "planet", "planet procgen" },
    .{ "procedural", "procgen seed planet" },
    .{ "voxel", "dig cave planet" },
    .{ "tunnel", "cave dig" },
    .{ "tree", "scatter trunk" },
    .{ "forest", "scatter tree" },
    .{ "bump", "collision solid" },
    .{ "ocean", "water" },
    .{ "river", "water" },
    .{ "swim", "buoyancy water" },
    .{ "float", "buoyancy" },
    .{ "flag", "cloth" },
    .{ "cape", "cloth" },
    .{ "fabric", "cloth" },
    .{ "chain", "rope joint" },
    .{ "hinge", "joint hinge" },
    .{ "car", "vehicle" },
    .{ "drive", "vehicle" },
    .{ "wheel", "vehicle wheel" },
    .{ "pathfinding", "nav path find" },
    .{ "pathfind", "nav path find" },
    .{ "navigate", "nav path focus" },
    .{ "navmesh", "nav path" },
    .{ "chase", "nav path find move" },
    .{ "checkpoint", "checkpoint respawn" },
    .{ "respawn", "respawn checkpoint" },
    .{ "level", "level levels scene" },
    .{ "levels", "levels level scene" },
    .{ "best", "best score save progress" },
    .{ "highscore", "best score save" },
    .{ "persist", "persist save" },
    .{ "remember", "save persist" },
    .{ "load", "load" },
    .{ "event", "event on emit" },
    .{ "events", "event on emit" },
    .{ "message", "event emit send" },
    .{ "signal", "event emit" },
    .{ "callback", "on event" },
    .{ "listen", "on event" },
    .{ "subscribe", "on event" },
    .{ "module", "require module" },
    .{ "import", "import" },
    .{ "include", "require" },
    .{ "expose", "fields inspector" },
    .{ "tweak", "fields inspector" },
    .{ "inspector", "fields inspector" },
    .{ "parameter", "fields field" },
    .{ "multiplayer", "network players match" },
    .{ "online", "network match host join" },
    .{ "coop", "local players player" },
    .{ "couch", "local players join" },
    .{ "seat", "seats join players" },
    .{ "lobby", "host join network" },
    .{ "lag", "latency network rewind" },
    .{ "fps", "perf frame bench" },
    .{ "performance", "perf bench budget" },
    .{ "optimize", "perf bench budget" },
    .{ "profile", "perf bench timings" },
    .{ "publish", "publish release" },
    .{ "release", "publish release" },
    .{ "ship", "publish package" },
    .{ "steam", "steam" },
    .{ "export", "build publish package" },
    .{ "screenshot", "screenshot" },
    .{ "photo", "screenshot" },
    .{ "assert", "expect" },
    .{ "verify", "test expect check" },
    .{ "pixel", "pixels" },
    .{ "golden", "golden" },
    .{ "cutscene", "film shot" },
    .{ "cinematic", "film shot" },
    .{ "dialogue", "talk conversation" },
    .{ "mission", "quest" },
    .{ "objective", "quest step" },
    .{ "sequence", "coroutine wait spawn" },
    .{ "localize", "strings language" },
    .{ "localization", "strings language" },
    .{ "translation", "strings language" },
    .{ "translate", "strings language" },
    .{ "language", "strings language" },
    .{ "font", "font fonts" },
    .{ "keybind", "input map action bind" },
    .{ "rebind", "input map action bind" },
    .{ "remap", "input map action" },
    .{ "nineslice", "slice image" },
    .{ "highlight", "outline focus" },
    .{ "combo", "cancel moves fighting" },
    .{ "combos", "cancel moves fighting" },
    .{ "ai", "cpu path nav" },
    .{ "smash", "breakable break shatter" },
    .{ "shatter", "breakable break" },
    .{ "break", "breakable break" },
    .{ "crate", "rigidbody breakable" },
    .{ "ladder", "ladder climb" },
    .{ "world2screen", "screen world" },
    .{ "mouse", "mouse cursor pointer" },
    .{ "cursor", "cursor mouse" },
    .{ "click", "click press button mouse" },
    .{ "drag", "mouse drag" },
    .{ "touchscreen", "touch" },
    .{ "wind", "wind" },
    .{ "reflection", "reflection probe" },
    .{ "mirror", "reflection" },
    .{ "lod", "lod" },
    .{ "credits", "credits" },
    .{ "settings", "setting settings" },
    .{ "options", "setting options" },
};

/// The engine's words for `word` (lower case), a space between; null when the
/// table has none.
pub fn synonymsOf(word: []const u8) ?[]const u8 {
    for (synonyms) |row| {
        if (std.mem.eql(u8, row[0], word)) return row[1];
    }
    var ours: [max_word]u8 = undefined;
    const asked = stem(&ours, word);
    for (synonyms) |row| {
        var theirs: [max_word]u8 = undefined;
        if (std.mem.eql(u8, stem(&theirs, row[0]), asked)) return row[1];
    }
    return null;
}

test "bounced light is one thing, and neither what bounces nor a light" {
    for ([_][]const u8{ "bounced_light", "Bounced light", "BouncedLight", "bouncing-lights" }) |text| {
        var tokens: Tokens = .{ .text = text };
        try std.testing.expectEqualStrings("bouncedlight", tokens.next().?);
        try std.testing.expectEqual(null, tokens.next());
    }
    var tokens: Tokens = .{ .text = "A light bounces. Light on bouncing balls, bounced" };
    for ([_][]const u8{ "a", "light", "bounces", "light", "on", "bouncing", "balls", "bounced" }) |expected| {
        try std.testing.expectEqualStrings(expected, tokens.next().?);
    }
    try std.testing.expectEqual(null, tokens.next());
}

test "an identifier splits into its words, and a word meets its other endings" {
    var tokens: Tokens = .{ .text = "zigame.physics.is_grounded FollowCamera Light2D HUDText" };
    for ([_][]const u8{ "zigame", "physics", "is", "grounded", "follow", "camera", "light", "2d", "hud", "text" }) |expected| {
        try std.testing.expectEqualStrings(expected, tokens.next().?);
    }
    try std.testing.expectEqual(null, tokens.next());
    var whose: Tokens = .{ .text = "the player's color, a pad’s button, 's s" };
    for ([_][]const u8{ "the", "player", "color", "a", "pad", "button", "s", "s" }) |expected| {
        try std.testing.expectEqualStrings(expected, whose.next().?);
    }
    try std.testing.expectEqual(null, whose.next());
    for ([_][2][]const u8{
        .{ "jumping", "jump" },             .{ "moving", "move" },    .{ "platforms", "platform" }, .{ "enemies", "enemy" },
        .{ "running", "run" },              .{ "spawned", "spawn" },  .{ "particles", "particle" }, .{ "boxes", "box" },
        .{ "collectibles", "collectible" }, .{ "rotated", "rotate" },
    }) |pair| try std.testing.expectEqual(termOf(pair[1]), termOf(pair[0]));
    // Words that only look like an ending keep it.
    for ([_][2][]const u8{ .{ "press", "pres" }, .{ "string", "str" }, .{ "speed", "spe" }, .{ "bus", "bu" }, .{ "trailers", "trail" }, .{ "harder", "hard" }, .{ "bigger", "big" } }) |pair| {
        try std.testing.expect(termOf(pair[0]) != termOf(pair[1]));
    }
}

/// The engine's words for the phrase `first second`, or null.
pub fn phrase(first: []const u8, second: []const u8) ?[]const u8 {
    for (synonyms) |row| {
        const space = std.mem.indexOfScalar(u8, row[0], ' ') orelse continue;
        if (termOf(row[0][0..space]) == termOf(first) and termOf(row[0][space + 1 ..]) == termOf(second)) return row[1];
    }
    return null;
}

test "every synonym row is one or two lower-case words and engine words, and no word has two rows" {
    for (synonyms, 0..) |row, index| {
        for (row[0]) |char| try std.testing.expect(std.ascii.isLower(char) or std.ascii.isDigit(char) or char == ' ');
        try std.testing.expect(row[1].len != 0);
        for (synonyms[index + 1 ..]) |other| {
            if (std.mem.eql(u8, row[0], other[0])) {
                std.debug.print("\"{s}\" has two rows\n", .{row[0]});
                return error.TestUnexpectedResult;
            }
        }
    }
}
