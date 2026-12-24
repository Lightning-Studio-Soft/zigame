//! **The words for a shot that `shot_words.zig` knows**, in small letters, a dash as
//! a space. A phrase is here only if it speaks of the picture whoever stands in it:
//! "moves" and "past" are what people do as well, so those are left to the reader.
const std = @import("std");
const Size = @import("timeline_file.zig").Size;

pub const Height = enum { high, low, level, top };
pub const Pace = enum { slow, fast };

/// What a word, or a few in a row, mean.
pub const Meaning = union(enum) {
    size: Size,
    /// Degrees round them.
    side: f32,
    /// Which way round, to their left (true) or their right: as far as another word
    /// says, or as is usual.
    left: bool,
    height: Height,
    /// Nearer (true) or further.
    move: bool,
    pace: Pace,
    held,
    little,
    /// How it follows the shot before.
    glide,
    cut,
    /// Somebody's shoulder, or so many seconds.
    over,
    shoulder,
    /// The one named after it, or before it, is sharp.
    focus,
    in_focus,
    /// The background is soft.
    shallow,
    look,
    behind,
    /// The player's own camera.
    game,
    both,
    says,
    also,
    fade_in,
    fade_out,
    white,
    bars,
};

/// Tried before the names of the scene: "the player's camera" is not about the one
/// called Player.
pub const of_the_player = [_][]const u8{
    "back to the player",  "back to player",    "back to the game", "back to game",
    "the player s camera", "player s camera",   "player camera",    "the player s view",
    "player s view",       "the game s camera", "game s camera",    "game camera",
    "gameplay",
};

/// The longer first wherever one begins with another.
pub const phrases = [_]struct { []const u8, Meaning }{
    // How much of them.
    .{ "extreme close up", .{ .size = .detail } },
    .{ "extreme closeup", .{ .size = .detail } },
    .{ "very close", .{ .size = .detail } },
    .{ "detail", .{ .size = .detail } },
    .{ "insert", .{ .size = .detail } },
    .{ "eyes", .{ .size = .detail } },
    .{ "close up", .{ .size = .close } },
    .{ "closeup", .{ .size = .close } },
    .{ "head and shoulders", .{ .size = .close } },
    .{ "close", .{ .size = .close } },
    .{ "tight", .{ .size = .close } },
    .{ "medium", .{ .size = .medium } },
    .{ "mid", .{ .size = .medium } },
    .{ "waist up", .{ .size = .medium } },
    .{ "waist", .{ .size = .medium } },
    .{ "head to toe", .{ .size = .full } },
    .{ "head to feet", .{ .size = .full } },
    .{ "full", .{ .size = .full } },
    .{ "establishing", .{ .size = .wide } },
    .{ "wide", .{ .size = .wide } },
    .{ "long shot", .{ .size = .wide } },
    .{ "master", .{ .size = .wide } },
    .{ "two shot", .both },
    .{ "the two of them", .both },
    .{ "both of them", .both },
    .{ "both", .both },
    .{ "them", .both },

    // From where.
    .{ "three quarter left", .{ .side = 45 } },
    .{ "three quarter right", .{ .side = -45 } },
    .{ "three quarter", .{ .side = 45 } },
    .{ "from the front left", .{ .side = 45 } },
    .{ "from the front right", .{ .side = -45 } },
    .{ "from the back left", .{ .side = 135 } },
    .{ "from the back right", .{ .side = -135 } },
    .{ "from the left side", .{ .left = true } },
    .{ "from the right side", .{ .left = false } },
    .{ "from the left", .{ .left = true } },
    .{ "from the right", .{ .left = false } },
    .{ "from left", .{ .left = true } },
    .{ "from right", .{ .left = false } },
    .{ "from the side", .{ .side = 90 } },
    .{ "from the front", .{ .side = 0 } },
    .{ "from the back", .{ .side = 180 } },
    .{ "from their left", .{ .left = true } },
    .{ "from their right", .{ .left = false } },
    .{ "head on", .{ .side = 0 } },
    .{ "in profile", .{ .side = 90 } },
    .{ "profile", .{ .side = 90 } },
    .{ "from behind", .behind },
    .{ "bird s eye", .{ .height = .top } },
    .{ "birds eye", .{ .height = .top } },
    .{ "bird eye", .{ .height = .top } },
    .{ "from high above", .{ .height = .top } },
    .{ "overhead", .{ .height = .top } },
    .{ "top down", .{ .height = .top } },
    .{ "from above", .{ .height = .high } },
    .{ "from high", .{ .height = .high } },
    .{ "high angle", .{ .height = .high } },
    .{ "high shot", .{ .height = .high } },
    .{ "from below", .{ .height = .low } },
    .{ "from low", .{ .height = .low } },
    .{ "low angle", .{ .height = .low } },
    .{ "low shot", .{ .height = .low } },
    .{ "eye level", .{ .height = .level } },
    .{ "over the shoulder", .shoulder },
    .{ "ots", .shoulder },
    .{ "shoulder", .shoulder },
    .{ "over", .over },

    // How it moves.
    .{ "push in", .{ .move = true } },
    .{ "pushes in", .{ .move = true } },
    .{ "pushing in", .{ .move = true } },
    .{ "push on", .{ .move = true } },
    .{ "zoom in", .{ .move = true } },
    .{ "zooms in", .{ .move = true } },
    .{ "zooming in", .{ .move = true } },
    .{ "dolly in", .{ .move = true } },
    .{ "creep in", .{ .move = true } },
    .{ "creeps in", .{ .move = true } },
    .{ "move in", .{ .move = true } },
    .{ "moves in", .{ .move = true } },
    .{ "pull out", .{ .move = false } },
    .{ "pulls out", .{ .move = false } },
    .{ "pull back", .{ .move = false } },
    .{ "pulls back", .{ .move = false } },
    .{ "pulling back", .{ .move = false } },
    .{ "zoom out", .{ .move = false } },
    .{ "zooms out", .{ .move = false } },
    .{ "zooming out", .{ .move = false } },
    .{ "dolly out", .{ .move = false } },
    .{ "dolly back", .{ .move = false } },
    .{ "slowly", .{ .pace = .slow } },
    .{ "slow", .{ .pace = .slow } },
    .{ "gently", .{ .pace = .slow } },
    .{ "quickly", .{ .pace = .fast } },
    .{ "quick", .{ .pace = .fast } },
    .{ "fast", .{ .pace = .fast } },
    .{ "handheld", .held },
    .{ "hand held", .held },
    .{ "shaky", .held },
    .{ "slightly", .little },
    .{ "a little", .little },

    // How it follows the one before.
    .{ "hard cut", .cut },
    .{ "cuts to", .cut },
    .{ "cut", .cut },
    .{ "glides", .glide },
    .{ "glide", .glide },
    .{ "blends", .glide },
    .{ "blend", .glide },
    .{ "camera moves", .glide },
    .{ "move over", .glide },
    .{ "move to", .glide },
    .{ "swing to", .glide },
    .{ "swing over", .glide },

    // What is sharp, and whom somebody looks at.
    .{ "shallow focus", .shallow },
    .{ "shallow depth of field", .shallow },
    .{ "blurred background", .shallow },
    .{ "background blurred", .shallow },
    .{ "soft background", .shallow },
    .{ "background soft", .shallow },
    .{ "bokeh", .shallow },
    .{ "in focus", .in_focus },
    .{ "focused", .focus },
    .{ "focuses", .focus },
    .{ "focus", .focus },
    .{ "looking", .look },
    .{ "looks", .look },
    .{ "look", .look },
    .{ "facing", .look },
    .{ "faces", .look },
    .{ "towards", .look },
    .{ "toward", .look },

    // Light and dark, and the shape of the picture.
    .{ "fade in", .fade_in },
    .{ "fades in", .fade_in },
    .{ "fade up", .fade_in },
    .{ "fade from", .fade_in },
    .{ "from black", .fade_in },
    .{ "fade out", .fade_out },
    .{ "fades out", .fade_out },
    .{ "fade to", .fade_out },
    .{ "fades to", .fade_out },
    .{ "to black", .fade_out },
    .{ "white", .white },
    .{ "letterbox", .bars },
    .{ "bars", .bars },

    .{ "says", .says },
    .{ "asks", .says },
    .{ "answers", .says },
    .{ "replies", .says },
    .{ "shouts", .says },
    .{ "whispers", .says },
    .{ "and", .also },
};

/// Words every sentence has.
pub const filler = std.StaticStringMap(void).initComptime(.{
    .{"a"},     .{"an"},     .{"the"},     .{"of"},      .{"on"},        .{"at"},       .{"in"},    .{"to"},    .{"from"},
    .{"for"},   .{"into"},   .{"up"},      .{"by"},      .{"with"},      .{"as"},       .{"then"},  .{"now"},   .{"is"},
    .{"are"},   .{"it"},     .{"its"},     .{"he"},      .{"she"},       .{"they"},     .{"him"},   .{"his"},   .{"her"},
    .{"their"}, .{"s"},      .{"we"},      .{"see"},     .{"back"},      .{"black"},    .{"shot"},  .{"shots"}, .{"view"},
    .{"angle"}, .{"camera"}, .{"picture"}, .{"frame"},   .{"frames"},    .{"film"},     .{"films"}, .{"hold"},  .{"holds"},
    .{"stay"},  .{"stays"},  .{"follow"},  .{"follows"}, .{"following"}, .{"tracking"},
});

/// Whether `word` begins a phrase or says nothing: no name of a scene is known by
/// that one word of it.
pub fn begins(word: []const u8) bool {
    if (filler.has(word)) return true;
    for (phrases) |phrase| {
        const first = phrase[0][0 .. std.mem.findScalar(u8, phrase[0], ' ') orelse phrase[0].len];
        if (std.mem.eql(u8, first, word)) return true;
    }
    return false;
}

test "a phrase that another begins with comes after it" {
    for (phrases, 0..) |phrase, index| {
        for (phrases[0..index]) |before| {
            if (!std.mem.startsWith(u8, phrase[0], before[0])) continue;
            if (phrase[0].len > before[0].len and phrase[0][before[0].len] != ' ') continue;
            std.debug.print("\"{s}\" is never read: \"{s}\" is before it\n", .{ phrase[0], before[0] });
            return error.TestUnexpectedResult;
        }
    }
}
