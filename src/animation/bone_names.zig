//! **What a bone's name says it is** (docs/PHYSICS.md → "A body from a
//! skeleton"): `LeftUpLeg`, `thigh.L`, `thigh_l`, `Bip01 L Thigh` and `lThigh`
//! are all a left thigh. Every modelling tool names its bones its own way, so
//! this reads the words in a name, not one tool's list: split at capitals,
//! digits and punctuation, a side taken out, what is left looked up.
//!
//! A name is a hint, never the whole answer: `animation/rig.zig` puts it
//! together with where the bone stands and what hangs from it (a fox's
//! `LeftForeArm` is a leg, because it stands on the ground).
const std = @import("std");

/// Which side of the body.
pub const Side = enum(u8) {
    middle = 0,
    left = 1,
    right = 2,

    /// The other side (the middle has none).
    pub fn other(self: Side) Side {
        return switch (self) {
            .middle => .middle,
            .left => .right,
            .right => .left,
        };
    }
};

/// What the words of a name mean.
pub const Kind = enum(u8) {
    /// Nothing this file knows.
    unknown,
    /// Above the body: the armature's own root.
    root,
    pelvis,
    spine,
    chest,
    neck,
    head,
    /// A collarbone or a shoulder blade.
    collar,
    /// `shoulder`: a collarbone in one tool, an upper arm in another.
    shoulder,
    /// `arm` alone: the upper arm, or one of a numbered arm's bones.
    arm,
    upper_arm,
    forearm,
    hand,
    /// `leg` alone: the shin beside an `upleg`, else one of a leg's bones.
    leg,
    thigh,
    shin,
    foot,
    toe,
    thumb,
    index,
    middle,
    ring,
    pinky,
    /// A finger with no name of its own, a bone of the palm.
    finger,
    tail,
    wing,
    /// A bone that only spreads a limb's twist along the skin.
    twist,
    /// Jaw, eyes, ears, horns: they go where the head goes.
    face,
    /// Hair, clothes, a weapon: worn or carried.
    loose,
    /// An animator's handle (an IK target, a pole): no flesh.
    helper,
    /// The end marker some exporters add after a chain's last bone.
    tip,

    /// A bone that never has a body part of its own, whatever its size.
    pub fn rides(self: Kind) bool {
        return switch (self) {
            .toe, .thumb, .index, .middle, .ring, .pinky, .finger, .twist, .face, .loose, .helper, .tip => true,
            else => false,
        };
    }

    /// A finger, the thumb included.
    pub fn isFinger(self: Kind) bool {
        return switch (self) {
            .thumb, .index, .middle, .ring, .pinky, .finger => true,
            else => false,
        };
    }

    /// Part of an arm by its name.
    pub fn ofArm(self: Kind) bool {
        return switch (self) {
            .shoulder, .arm, .upper_arm, .forearm, .hand => true,
            else => false,
        };
    }

    /// Part of a leg by its name.
    pub fn ofLeg(self: Kind) bool {
        return switch (self) {
            .leg, .thigh, .shin, .foot, .toe => true,
            else => false,
        };
    }
};

/// A bone's name, read.
pub const Name = struct {
    kind: Kind = .unknown,
    side: Side = .middle,
    /// The last number in the name (`spine_02` is 2), 0 when it has none.
    number: u16 = 0,
};

/// Most words read of one name; a longer name's tail is ignored.
const max_words = 12;

/// Words that say nothing: a tool's prefix, a word every bone of it carries.
const noise = [_][]const u8{ "mixamorig", "bip", "biped", "valvebiped", "def", "org", "mch", "bone", "bn", "jnt", "joint", "jt", "b", "j", "c", "sk", "cc", "base", "skeleton", "f", "s", "stretch", "deform" };

/// How a rule's word is looked for.
const Match = enum {
    /// It is one of the name's words.
    word,
    /// It is anywhere in the letters of the name put together.
    inside,
};

const Rule = struct { kind: Kind, match: Match, words: []const []const u8 };

/// Looked up in this order, the first that fits wins: what rides on another
/// bone before the bone it rides on (`LeftHandIndex1` is a finger, `HeadTop_End`
/// a tip), a word that is another's tail after it (`forearm` before `arm`).
const rules = [_]Rule{
    .{ .kind = .loose, .match = .inside, .words = &.{ "hair", "ponytail", "pigtail", "braid", "skirt", "cape", "cloak", "cloth", "scarf", "ribbon", "breast", "boob", "glute", "buttock", "weapon", "sword", "shield", "holster", "quiver", "feather", "strap", "earring", "necklace", "backpack" } },
    .{ .kind = .loose, .match = .word, .words = &.{ "butt", "gun", "prop", "bag", "belt", "hat", "helmet", "mane", "fur", "pocket", "dress", "robe", "coat" } },
    .{ .kind = .helper, .match = .word, .words = &.{ "ik", "pole", "target", "ctrl", "control", "effector", "locator", "goal", "helper", "attach", "socket", "slot" } },
    .{ .kind = .tip, .match = .word, .words = &.{ "end", "tip", "nub", "leaf", "site" } },
    .{ .kind = .twist, .match = .inside, .words = &.{ "twist", "bendy" } },
    .{ .kind = .twist, .match = .word, .words = &.{ "roll", "tw" } },
    .{ .kind = .face, .match = .inside, .words = &.{ "eyelid", "eyebrow", "eyeball", "nostril", "tongue", "cheek", "whisker", "antler", "forehead", "snout", "muzzle", "teeth", "beard", "mouth" } },
    .{ .kind = .face, .match = .word, .words = &.{ "jaw", "eye", "eyes", "brow", "lip", "lips", "nose", "ear", "ears", "tooth", "chin", "horn", "horns", "face", "lid", "lids" } },
    .{ .kind = .chest, .match = .inside, .words = &.{ "chest", "ribcage", "thorax", "sternum" } },
    .{ .kind = .chest, .match = .word, .words = &.{ "rib", "ribs" } },
    .{ .kind = .spine, .match = .inside, .words = &.{ "spine", "abdomen", "waist", "torso", "belly", "stomach", "lumbar" } },
    .{ .kind = .neck, .match = .inside, .words = &.{"neck"} },
    .{ .kind = .head, .match = .inside, .words = &.{ "head", "skull" } },
    .{ .kind = .pelvis, .match = .inside, .words = &.{ "pelvis", "hips" } },
    .{ .kind = .thumb, .match = .inside, .words = &.{"thumb"} },
    .{ .kind = .toe, .match = .word, .words = &.{ "ball", "toe", "toes" } },
    .{ .kind = .toe, .match = .inside, .words = &.{ "toebase", "bigtoe" } },
    .{ .kind = .pinky, .match = .inside, .words = &.{ "pinky", "pinkie" } },
    .{ .kind = .pinky, .match = .word, .words = &.{ "little", "pink" } },
    .{ .kind = .finger, .match = .inside, .words = &.{ "finger", "metacarpal", "carpal", "knuckle", "claw" } },
    .{ .kind = .finger, .match = .word, .words = &.{"palm"} },
    .{ .kind = .index, .match = .word, .words = &.{"index"} },
    .{ .kind = .middle, .match = .word, .words = &.{ "middle", "mid" } },
    .{ .kind = .ring, .match = .word, .words = &.{"ring"} },
    .{ .kind = .tail, .match = .inside, .words = &.{"tail"} },
    .{ .kind = .wing, .match = .inside, .words = &.{"wing"} },
    .{ .kind = .wing, .match = .word, .words = &.{ "fin", "fins", "flipper" } },
    .{ .kind = .collar, .match = .inside, .words = &.{ "clavicle", "collar", "scapula", "shoulderblade" } },
    .{ .kind = .forearm, .match = .inside, .words = &.{ "forearm", "lowerarm", "lowarm", "armlower", "armlow", "elbow", "forarm" } },
    .{ .kind = .upper_arm, .match = .inside, .words = &.{ "upperarm", "uparm", "armupper", "armup", "humerus", "bicep" } },
    .{ .kind = .shoulder, .match = .inside, .words = &.{ "shoulder", "shldr" } },
    .{ .kind = .hand, .match = .inside, .words = &.{ "hand", "wrist" } },
    .{ .kind = .thigh, .match = .inside, .words = &.{ "thigh", "upleg", "upperleg", "legupper", "legup", "femur" } },
    .{ .kind = .shin, .match = .inside, .words = &.{ "shin", "calf", "lowerleg", "lowleg", "leglower", "leglow", "knee", "tibia" } },
    .{ .kind = .foot, .match = .inside, .words = &.{ "foot", "ankle", "hoof", "metatars", "heel" } },
    .{ .kind = .foot, .match = .word, .words = &.{ "paw", "hock" } },
    .{ .kind = .pelvis, .match = .word, .words = &.{ "hip", "cog" } },
    .{ .kind = .arm, .match = .word, .words = &.{ "arm", "arms" } },
    .{ .kind = .leg, .match = .word, .words = &.{ "leg", "legs", "foreleg", "hindleg", "backleg", "frontleg" } },
    .{ .kind = .spine, .match = .word, .words = &.{ "back", "body", "trunk" } },
    .{ .kind = .root, .match = .word, .words = &.{ "root", "armature", "reference", "master", "world", "origin", "global", "trajectory", "motion", "main" } },
};

const Words = struct {
    list: [max_words][]const u8 = undefined,
    count: usize = 0,

    fn add(self: *Words, word: []const u8) void {
        if (word.len == 0 or self.count == max_words) return;
        self.list[self.count] = word;
        self.count += 1;
    }

    fn slice(self: *const Words) []const []const u8 {
        return self.list[0..self.count];
    }
};

/// Longest name read; a longer one's end is ignored.
const max_letters = 128;

/// Read `name`.
pub fn read(name: []const u8) Name {
    var lower_buffer: [max_letters]u8 = undefined;
    const kept = name[0..@min(name.len, max_letters)];
    const lower = std.ascii.lowerString(&lower_buffer, kept);

    var words: Words = .{};
    var out: Name = .{};
    var at: usize = 0;
    while (at < kept.len) {
        const start = at;
        if (std.ascii.isDigit(kept[at])) {
            while (at < kept.len and std.ascii.isDigit(kept[at])) at += 1;
            out.number = std.fmt.parseInt(u16, kept[start..at], 10) catch out.number;
        } else if (std.ascii.isAlphabetic(kept[at])) {
            at += 1;
            while (at < kept.len and std.ascii.isAlphabetic(kept[at]) and !startsWord(kept, at)) at += 1;
            takeWord(&words, &out, lower[start..at]);
        } else {
            at += 1;
        }
    }
    out.kind = lookUp(words.slice());
    // `LeftHip` is a thigh; the hips are in the middle.
    if (out.kind == .pelvis and out.side != .middle) out.kind = if (inside(words.slice(), "pelvis")) .loose else .thigh;
    return out;
}

/// Whether the capital at `at` starts a new word: after a small letter
/// (`upLeg`), or before one with capitals behind it (`RThigh`).
fn startsWord(name: []const u8, at: usize) bool {
    if (!std.ascii.isUpper(name[at])) return false;
    if (std.ascii.isLower(name[at - 1])) return true;
    return at + 1 < name.len and std.ascii.isLower(name[at + 1]);
}

/// Put one word where it belongs: the side, or the words to look up.
fn takeWord(words: *Words, out: *Name, word: []const u8) void {
    if (sideOf(word)) |side| {
        out.side = side;
        return;
    }
    // `leftarm`, `righteye`: a side written into the word.
    for ([_]struct { []const u8, Side }{ .{ "left", .left }, .{ "right", .right } }) |pair| {
        if (word.len > pair[0].len and std.mem.startsWith(u8, word, pair[0])) {
            out.side = pair[1];
            return words.add(word[pair[0].len..]);
        }
    }
    for (noise) |empty| {
        if (std.mem.eql(u8, word, empty)) return;
    }
    words.add(word);
}

/// The side a whole word names: `l`, `left`, and the two-letter corners of a
/// four-legged rig (`lf`: left front).
fn sideOf(word: []const u8) ?Side {
    const left = [_][]const u8{ "l", "left", "lft", "lf", "lh", "lb", "fl", "bl", "hl" };
    const right = [_][]const u8{ "r", "right", "rgt", "rt", "rf", "rh", "rb", "fr", "br", "hr" };
    for (left) |name| {
        if (std.mem.eql(u8, word, name)) return .left;
    }
    for (right) |name| {
        if (std.mem.eql(u8, word, name)) return .right;
    }
    return null;
}

fn lookUp(words: []const []const u8) Kind {
    for (rules) |rule| {
        for (rule.words) |wanted| {
            const found = switch (rule.match) {
                .word => hasWord(words, wanted),
                .inside => inside(words, wanted),
            };
            if (found) return rule.kind;
        }
    }
    return .unknown;
}

fn hasWord(words: []const []const u8, wanted: []const u8) bool {
    for (words) |word| {
        if (std.mem.eql(u8, word, wanted)) return true;
    }
    return false;
}

/// Whether `wanted` is in the words written together (`up leg` has `upleg`).
fn inside(words: []const []const u8, wanted: []const u8) bool {
    var together: [max_letters]u8 = undefined;
    var length: usize = 0;
    for (words) |word| {
        @memcpy(together[length..][0..word.len], word);
        length += word.len;
    }
    return std.mem.indexOf(u8, together[0..length], wanted) != null;
}

test {
    _ = @import("bone_names_tests.zig");
}
