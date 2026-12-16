//! **The moves file's format, as data** (docs/FIGHTING.md → "The moveset file"):
//! every key `frame_data.parse` reads, with what it holds, its default and what
//! it means — the words a project's agent reads in `.zigame/fighting/moves.md`
//! (docs/PROJECT_FORMAT.md → "The agent guide").
//!
//! The parser asks for a key only through `value`, which does not compile for
//! a key that is not listed here, so a key cannot be added without being
//! described. `moves_format_tests.zig` holds the other direction: every key
//! listed is one the parser reads, and every default listed is the one it uses.
//!
//! Why it exists: Run 7 (2026-12-06) asked the editor's agent for a fighting
//! game; nothing in the project gave the format, and it learned the keys by
//! feeding `check` throwaway files, four minutes and about $2.
const std = @import("std");

/// Where a project has the format (`write`) and the files that show it.
pub const dir_path = ".zigame/fighting";
pub const format_path = dir_path ++ "/moves.md";

/// A file every project has, for its agent to copy and change.
pub const Example = struct {
    path: []const u8,
    text: []const u8,
};

/// **The example fighter**, Juniper: invented for the engine, a move of each
/// kind. The tests here parse it and the fighting recipe's test plays it.
pub const fighter: Example = .{ .path = dir_path ++ "/juniper.moves.json", .text = @embedFile("guide/juniper.moves.json") };
/// A CPU opponent, over `zigame.fight.set_input`.
pub const cpu: Example = .{ .path = dir_path ++ "/cpu.lua", .text = @embedFile("guide/cpu.lua") };
/// The mirrored clips of a fighter that faces left.
pub const facing: Example = .{ .path = dir_path ++ "/facing.lua", .text = @embedFile("guide/facing.lua") };

pub const examples = [_]Example{ fighter, cpu, facing };

/// One key of one of the file's objects.
pub const Key = struct {
    name: []const u8,
    /// Its default, as JSON: leaving the key out is the same as writing this.
    /// Empty when leaving it out cannot be written, and `about` says what it does.
    default: []const u8 = "",
    /// The object does not load without it.
    required: bool = false,
    /// What it holds and what it does. Consecutive keys with the same words
    /// are written as one line.
    about: []const u8,
};

/// The file's objects: the file itself, and everything nested in it.
pub const Object = enum {
    moveset,
    stance,
    scaling,
    animation,
    clip,
    move,
    box,
    hit,
    cancel,
    movement,
    projectile,

    /// Its heading in the guide.
    pub fn title(self: Object) []const u8 {
        return switch (self) {
            .moveset => "The file",
            .stance => "`standing`, `crouching`, `airborne`",
            .scaling => "`scaling`: what a combo's later hits lose",
            .animation => "`animation`",
            .clip => "A clip with a hold, in `animation`",
            .move => "One of `moves`",
            .box => "One of a move's `boxes`",
            .hit => "A move's `hit`",
            .cancel => "One of a move's `cancels`",
            .movement => "One of a move's `movement`",
            .projectile => "A move's `projectile`",
        };
    }

    /// Its keys, in the order the guide lists them.
    pub fn keys(self: Object) []const Key {
        return switch (self) {
            .moveset => &moveset_keys,
            .stance => &stance_keys,
            .scaling => &scaling_keys,
            .animation => &animation_keys,
            .clip => &clip_keys,
            .move => &move_keys,
            .box => &box_keys,
            .hit => &hit_keys,
            .cancel => &cancel_keys,
            .movement => &movement_keys,
            .projectile => &projectile_keys,
        };
    }

    /// Whether `name` is one of its keys.
    pub fn has(self: Object, name: []const u8) bool {
        for (self.keys()) |key| {
            if (std.mem.eql(u8, key.name, name)) return true;
        }
        return false;
    }
};

const stance_about = "an object, below: where it is hit, and its body, in that stance. Give all three: with no `hurt` boxes nothing can hit it";
const state_about = "the model's clip in that state: a name, or an object, below. Left out: a clip of the state's own name";

const moveset_keys = [_]Key{
    .{ .name = "name", .default = "\"\"", .about = "the fighter's name" },
    .{ .name = "health", .default = "1000", .about = "at each round's start" },
    .{ .name = "meter_max", .default = "1000", .about = "the most meter it can hold; a round keeps the last one's" },
    .{ .name = "walk_forward", .default = "0.035", .about = "speed" },
    .{ .name = "walk_back", .default = "0.028", .about = "speed" },
    .{ .name = "jump_velocity", .default = "0.12", .about = "a jump's speed up" },
    .{ .name = "jump_forward", .default = "0.03", .about = "a diagonal jump's speed along the ground" },
    .{ .name = "gravity", .default = "0.0045", .about = "speed lost upward each frame in the air" },
    .{ .name = "friction", .default = "0.001", .about = "speed a pushback loses each frame" },
    .{ .name = "knockdown_frames", .default = "40", .about = "on the floor, where nothing hits it" },
    .{ .name = "landing_frames", .default = "3", .about = "after a jump, before it can act" },
    .{ .name = "standing", .default = "{}", .about = stance_about },
    .{ .name = "crouching", .default = "{}", .about = stance_about },
    .{ .name = "airborne", .default = "{}", .about = stance_about },
    .{ .name = "buttons", .default = "\"LMHS\"", .about = "the letters commands use: capitals, at most 8" },
    .{ .name = "actions", .about = "a list: the input action each letter reads, in order. Left out: L `light`, M `medium`, H `heavy`, S `special`, P `punch`, K `kick`, any other its lower case" },
    .{ .name = "scaling", .default = "{}", .about = "an object, below" },
    .{ .name = "animation", .default = "{}", .about = "an object, below: the model's clips" },
    .{ .name = "moves", .default = "[]", .about = "a list of at most 64 moves, below" },
};

const stance_keys = [_]Key{
    .{ .name = "hurt", .default = "[]", .about = "a list of boxes: where it can be hit" },
    .{ .name = "push", .about = "one box: the body that keeps two fighters apart" },
};

const scaling_keys = [_]Key{
    .{ .name = "full_hits", .default = "1", .about = "hits at full damage" },
    .{ .name = "step", .default = "10", .about = "percent less for each hit after them" },
    .{ .name = "minimum", .default = "10", .about = "the least percent a hit deals" },
};

const animation_keys = [_]Key{
    .{ .name = "step", .default = "1", .about = "frames each pose holds, 1 to 12: 2 is \"on twos\"" },
    .{ .name = "idle", .about = state_about },
    .{ .name = "walk_forward", .about = state_about },
    .{ .name = "walk_back", .about = state_about },
    .{ .name = "crouch", .about = state_about },
    .{ .name = "jump", .about = state_about },
    .{ .name = "hitstun", .about = state_about },
    .{ .name = "blockstun", .about = state_about },
    .{ .name = "knockdown", .about = state_about },
    .{ .name = "landing", .about = "the same; left out, the crouch's" },
    .{ .name = "thrown", .about = "the same; left out, the hitstun's" },
    .{ .name = "ko", .about = "the same; left out, the knockdown's" },
};

const clip_keys = [_]Key{
    .{ .name = "clip", .required = true, .about = "the clip's name" },
    .{ .name = "hold", .default = "0", .about = "stop on this clip frame and hold it (a KO on the floor); 0 plays to the end" },
};

const move_keys = [_]Key{
    .{ .name = "name", .required = true, .about = "its own, unique in the file" },
    .{ .name = "command", .required = true, .about = "what starts it (\"Commands\" below)" },
    .{ .name = "frames", .required = true, .about = "how long it lasts: a whole number" },
    .{ .name = "level", .default = "\"normal\"", .about = "`normal`, `command_normal`, `special`, `super` or `throw`" },
    .{ .name = "from", .default = "[\"standing\"]", .about = "where it may start: any of `standing`, `crouching`, `airborne`" },
    .{ .name = "boxes", .default = "[]", .about = "a list, below: when and where it hits" },
    .{ .name = "hit", .default = "{}", .about = "an object, below: what a hit does" },
    .{ .name = "cancels", .default = "[]", .about = "a list, below: what it may turn into, early (a combo)" },
    .{ .name = "movement", .default = "[]", .about = "a list, below: a lunge, a hop" },
    .{ .name = "projectile", .about = "an object, below: a thing it throws" },
    .{ .name = "invincible", .about = "`[first, last]`: frames nothing hits it" },
    .{ .name = "meter_cost", .default = "0", .about = "meter it spends; with less it does not start (a super)" },
    .{ .name = "tech_window", .default = "7", .about = "a throw's: frames the held one has to break it with a throw" },
    .{ .name = "clip", .about = "the model's clip, its `name` when left out: clip frame n, at 60 a second, shows on move frame n" },
    .{ .name = "step", .about = "its own `animation` `step`" },
};

const box_keys = [_]Key{
    .{ .name = "frames", .required = true, .about = "`[first, last]`. Hit boxes with one first frame hit once between them; another first frame is another hit" },
    .{ .name = "kind", .required = true, .about = "`hit`; `throw` (all a throw may have: it grabs on the ground and cannot be blocked); `hurt` or `push`, in place of the stance's" },
    .{ .name = "box", .required = true, .about = "`[x, y, width, height]`" },
};

const hit_keys = [_]Key{
    .{ .name = "damage", .default = "0", .about = "health it takes" },
    .{ .name = "chip", .default = "0", .about = "health it takes through a block" },
    .{ .name = "hitstun", .default = "0", .about = "frames the one hit cannot act" },
    .{ .name = "blockstun", .default = "0", .about = "the same, after a block" },
    .{ .name = "hitstop", .default = "8", .about = "frames both freeze: the weight of it" },
    .{ .name = "pushback", .default = "0", .about = "the speed it slides the other away" },
    .{ .name = "guard", .default = "\"mid\"", .about = "`mid`, `high` (blocked standing), `low` (blocked crouching) or `unblockable`" },
    .{ .name = "knockdown", .default = "false", .about = "`true` puts it on the floor" },
    .{ .name = "launch", .default = "0", .about = "the speed it throws the other up: a juggle, then a knockdown" },
    .{ .name = "meter_gain", .default = "0", .about = "meter for the attacker, half on a block; a throw gives none" },
    .{ .name = "impact_frames", .default = "0", .about = "frames of the impact look (a `PostProcess` on the `FightCamera`)" },
};

const cancel_keys = [_]Key{
    .{ .name = "frames", .required = true, .about = "`[first, last]`: when it may" },
    .{ .name = "into", .required = true, .about = "a list of move names, or levels for all of that level" },
    .{ .name = "on", .default = "[\"hit\", \"block\"]", .about = "how it has to have landed: any of `hit`, `block`, `whiff`" },
};

const movement_keys = [_]Key{
    .{ .name = "frames", .required = true, .about = "`[first, last]`" },
    .{ .name = "dx", .default = "0", .about = "its speed forward on those frames" },
    .{ .name = "dy", .default = "0", .about = "its speed up" },
};

const projectile_keys = [_]Key{
    .{ .name = "frame", .required = true, .about = "the move's frame it appears on" },
    .{ .name = "speed", .default = "0", .about = "forward" },
    .{ .name = "vy", .default = "0", .about = "up" },
    .{ .name = "offset", .default = "[0, 0]", .about = "`[forward, up]` from the fighter's feet" },
    .{ .name = "size", .default = "[0.3, 0.3]", .about = "`[width, height]`" },
    .{ .name = "lifetime", .default = "90", .about = "frames" },
    .{ .name = "max_active", .default = "1", .about = "how many of its own may be out" },
    .{ .name = "hits", .default = "1", .about = "hits before it is gone" },
    .{ .name = "hit", .about = "the move's `hit` when left out" },
};

/// `map`'s `key`, for the parser: a key that is not listed above does not
/// compile, so the format the agent reads can never be short of one.
pub fn value(map: std.json.ObjectMap, comptime object: Object, comptime key: []const u8) ?std.json.Value {
    comptime {
        @setEvalBranchQuota(10_000);
        if (!object.has(key)) @compileError("moves_format.zig does not describe \"" ++ key ++ "\" of a " ++ @tagName(object) ++ ": add it there, so a project's agent can read about it");
    }
    return map.get(key);
}

/// **The format, written for a project's agent**: every object with every
/// key, then the commands.
pub fn write(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
        \\# A fighter's moves file
        \\
        \\Written by the engine from its own parser. A fighter is one JSON file,
        \\`assets/fighters/<name>.moves.json`; `
    ++ fighter.path ++
        \\` is a whole one, with a move
        \\of each kind. Distances are metres, speeds metres a frame, times frames (60 a second).
        \\
        \\A box is `[x, y, width, height]`: `x` forward from the fighter's feet (mirrored when it faces
        \\left) and `y` up, both to the box's back bottom corner. `[first, last]` counts a move's frames
        \\from 1. **Bold** keys are required; a default is in brackets. A key that is not here is ignored
        \\without a word, so mind the spelling; a wrong value is refused by `check`, by its place
        \\(`moves[3].boxes[1]: ...`).
        \\
    );
    for (std.enums.values(Object)) |object| {
        try writer.print("\n## {s}\n\n", .{object.title()});
        const list = object.keys();
        var index: usize = 0;
        while (index < list.len) {
            // Keys that share their words share their line.
            var end = index + 1;
            while (end < list.len and std.mem.eql(u8, list[end].about, list[index].about)) end += 1;
            try writer.writeAll("- ");
            for (list[index..end], 0..) |key, at| {
                if (at != 0) try writer.writeAll(", ");
                if (key.required) try writer.print("**`{s}`**", .{key.name}) else try writer.print("`{s}`", .{key.name});
                // One line for several keys: an empty default says nothing.
                if (key.default.len != 0 and !(end - index > 1 and std.mem.eql(u8, key.default, "{}"))) try writer.print(" ({s})", .{key.default});
            }
            try writer.print(": {s}.\n", .{list[index].about});
            index = end;
        }
    }
    try writer.writeAll(
        \\
        \\## Commands
        \\
        \\Directions as on a number pad, the way the fighter faces: 6 forward, 4 back, 2 down, 8 up,
        \\5 none. Then button letters.
        \\
        \\- `L`: the button, whatever the direction.
        \\- `2M`, `6H`: the direction held on the press (2 is also 1 and 3).
        \\- `236H`, `214H`, `623H`, `41236S`: a motion, each step within 10 frames of the next and the
        \\  button within 8.
        \\- `[4]6H`: a charge: back held for 40 frames, then forward.
        \\- `LM`: two buttons together. `214~H`: letting H go counts too.
        \\- `66`, `44`: a double tap, with no button (a dash: a move with `movement` and no boxes).
        \\
        \\A held 1, 2 or 3 is crouching, so a `2H` needs `"from": ["crouching"]`, and a motion that may end
        \\low needs `["standing", "crouching"]`. One letter can be three moves, one for each `from`.
        \\When a press fits several: supers first, then specials, throws, command normals, normals;
        \\then the longer motion. A press waits 4 frames, and through a hit-stop, for the fighter to
        \\be free. Holding back blocks: 4 a `mid` or a `high`, 1 a `mid` or a `low`; nobody blocks in the air.
        \\
    );
}

test {
    _ = @import("moves_format_tests.zig");
}
