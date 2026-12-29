//! **Whose behaviour a project has** (docs/PROJECT_FORMAT.md -> "Behaviour"):
//! when zigame starts to do something else with the same game, a game finished
//! before that goes on as it was, until somebody turns the change on.
//!
//! **A change is a row of `table` and a field of `Set`**, and the code that
//! changed asks `of(manifest)` which way to go. A row is never deleted, and the
//! old way stays in the code beside it. What nobody can have built on needs no
//! row: a crash, a wrong message, a file nothing could read.
//!
//! **`project.json` says whose behaviour it is:**
//!
//!     "engine": "1.3.0",
//!     "behaviour": { "as": "1.0.0", "strict_save_keys": true }
//!
//! - With no block it is its `engine`'s, so a new project has the newest.
//! - `as` is another version's: `zigame upgrade` writes the one it moved the
//!   project from, when a change lies between the two (`moved`).
//! - A change's own name is that one change on or off, whatever the version
//!   says: how somebody takes one at a time (`turned`, `zigame behaviour`).
//!
//! The block is read leniently: what this zigame cannot use is `zigame check`'s
//! to name (`problems`), never a project that will not open.
const std = @import("std");
const builtin = @import("builtin");
const formats = @import("formats.zig");
const Manifest = @import("manifest.zig").Manifest;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The block's key in `project.json`.
pub const key = "behaviour";
/// The key in it that names a version.
pub const as_key = "as";

/// One thing zigame does otherwise since a version.
pub const Change = struct {
    /// Its name in `project.json`, and to `zigame behaviour`.
    name: []const u8,
    /// The same for a person who looks in Settings: what they have with it on,
    /// in a few plain words. Each row of `table` has one. An upgrade's report
    /// that was written before there were titles has none.
    title: []const u8 = "",
    /// The version that brought it: a project of an older one has `before`.
    since: []const u8,
    /// What happens with it on, for somebody who makes a game.
    now: []const u8,
    /// What happened until then, and does with it off.
    before: []const u8,
};

/// **Every change there is**, oldest first.
pub const table = [_]Change{
    .{
        .name = "strict_save_keys",
        .title = "Saved entities go back by their Persist key",
        .since = "1.1.0",
        .now = "loading a save puts a saved entity back onto the scene's only when both have the same Persist key, or both have none",
        .before = "loading a save puts a saved entity that has no Persist key onto whatever Persist entity has its id in the scene, and one with a key onto one without",
    },
    .{
        .name = "keep_new_variables",
        .title = "Old saves keep the game's new variables",
        .since = "1.1.0",
        .now = "loading a save from before the game had a variable gives that variable the value the scene starts with",
        .before = "loading a save takes away every variable the save does not know, so a script that asks for one the game has gained since finds none",
    },
    .{
        .name = "online_menus",
        .title = "Menus work while an online match waits",
        .since = "1.1.0",
        .now = "while a match the game opened does not run (it joins, waits for players, was refused or is over), the world waits, the screens answer, and the scripts that run while paused go on",
        .before = "once the game opens a match, nothing in it runs or answers until the match starts, and never again if the join is refused or the match ends",
    },
    .{
        .name = "host_runs_every_scene",
        .title = "Later scenes run at the host of an online match",
        .since = "1.1.0",
        .now = "in a state-sync match, the scripts, spawners and other behaviours of what has no Replicated run at the host alone, in a scene loaded or added later as in the first",
        .before = "in a state-sync match, the scripts, spawners and other behaviours of what has no Replicated run at the host alone in the first scene, and on every machine in one loaded or added later, so a spawner there makes its things once for each player",
    },
    .{
        .name = "clients_act_at_once",
        .title = "Shots, switches and coins answer at once online",
        .since = "1.1.0",
        .now = "in a state-sync match, a player sees what their Shooter, a Switch and a Collectible do in the tick they use them, and the host confirms it or takes it back; what Replicated sends a part of has the scene's values in the rest; a Mover, Hitbox or Spawner whose settings are sent runs at the host",
        .before = "in a state-sync match, a client sees a Switch turn and a Collectible go a round trip late, and its Shooter fires shots of its own there beside the host's; what Replicated sends a part of has the component's defaults in the rest; a Mover, Hitbox or Spawner whose settings are sent runs there too",
    },
    .{
        .name = "hear_script_variables",
        .title = "Reactions hear a script's variables",
        .since = "1.1.0",
        .now = "a game variable that a script changes is heard on the next frame by the reactions that wait for a variable, and zigame.on(\"variable\") hears every change",
        .before = "a reaction that waits for a variable hears only what a reaction or a pickup writes, never a script, and zigame.on(\"variable\") hears nothing",
    },
    .{
        .name = "slow_motion_in_window",
        .title = "Slow motion in the game's own window",
        .since = "1.1.0",
        .now = "zigame.time.set_scale changes how fast the game runs in its own window too (zigame run, a packaged game)",
        .before = "zigame.time.set_scale changes how fast the game runs in the editor and the browser, and does nothing in the game's own window",
    },
    .{
        .name = "day_events",
        .title = "Dawn and dusk are told to the game",
        .since = "1.1.0",
        .now = "under an atmosphere sky the events dawn and dusk are sent when the sun rises and sets, for zigame.on and for reactions on the entity with the Environment",
        .before = "nothing is said when the sun rises or sets, so only a script's own dawn and dusk are heard",
    },
    .{
        .name = "scenes_follow_origin",
        .title = "Scenes loaded later stand right in a big world",
        .since = "1.1.0",
        .now = "a scene loaded on top after a FloatingOrigin has moved stands where its file says",
        .before = "a scene loaded on top after a FloatingOrigin has moved stands as far from where its file says as the origin has moved, so the game has to move it back itself",
    },
    .{
        .name = "saves_follow_origin",
        .title = "Saves come back where they were, in a big world",
        .since = "1.1.0",
        .now = "a game saved after a FloatingOrigin has moved comes back where it was saved",
        .before = "a game saved after a FloatingOrigin has moved comes back as far from where it was saved as the origin has moved between the save and the load",
    },
    .{
        .name = "even_mouse_look",
        .title = "The mouse turns the view evenly on any screen",
        .since = "1.1.0",
        .now = "the same movement of the mouse turns the view as far on every screen",
        .before = "the faster the screen, the less a movement of the mouse turns the view: 2.4 times less at 144 Hz than at 60, and twice as far at 30 pictures a second",
    },
    .{
        .name = "sky_follows_origin",
        .title = "The sky keeps its height in a big world",
        .since = "1.1.0",
        .now = "under an atmosphere sky the air is as high over flat land after a FloatingOrigin has moved up or down as before",
        .before = "under an atmosphere sky the air starts at y = 0 wherever a FloatingOrigin has moved, so the sky and its light change at once when the origin goes up or down",
    },
    .{
        .name = "spin_follows_origin",
        .title = "Things keep spinning in a big world",
        .since = "1.1.0",
        .now = "a body that spins goes on spinning when a FloatingOrigin moves",
        .before = "a body stops spinning each time a FloatingOrigin moves, and keeps only its speed",
    },
    .{
        .name = "ground_made_anew",
        .title = "Ground changes when a script changes its numbers",
        .since = "1.1.0",
        .now = "a Planet or TerrainVolume whose seed, size or graph changes while the game plays is another ground at once, to see and to stand on",
        .before = "a Planet or TerrainVolume whose seed, size or graph changes while the game plays mostly goes on looking and holding things up as before, though zigame.planet answers for the new ground",
    },
    .{
        .name = "screens_draw_as_written",
        .title = "Screens draw pictures and words as written",
        .since = "1.1.0",
        .now = "a picture on a screen fills its box as its fit says, grows with the window above 1080p and is cut at its panel's round corners, a theme style's picture is on buttons too, a theme holds 192 styles, and Hebrew and Arabic are read from right to left",
        .before = "a picture on a screen is never bigger than its file and has square corners on a panel, a theme style's picture is on panels only, a theme keeps its first 12 styles, and the letters of Hebrew and Arabic stand from left to right",
    },
    .{
        .name = "speak_translations",
        .title = "The game speaks its player's language by itself",
        .since = "1.1.0",
        .now = "a player who has chosen no language reads the one their computer asks for, when the game has a strings file for it",
        .before = "a strings file of another language is read only once the player chooses that language",
    },
    .{
        .name = "screens_leave_matches_alone",
        .title = "A menu's values stay out of an online match",
        .since = "1.1.0",
        .now = "in a match where every machine runs the same game (lockstep, rollback), a button's reactions change no value of the game, only their own screen",
        .before = "a button's reactions change the game's values on that player's machine alone, so a match in lockstep or rollback goes apart",
    },
    .{
        .name = "plant_every_leg",
        .title = "Feet are planted on every model's legs",
        .since = "1.1.0",
        .now = "FootIk plants the foot of a leg whose bones the model's file mirrors or gives as matrices, as it does any other",
        .before = "FootIk bends a leg whose bones the model's file mirrors the wrong way, and leaves one it gives as matrices as the clip has it",
    },
    .{
        .name = "overlaps_find_all",
        .title = "A blast finds everybody in a full place",
        .since = "1.1.0",
        .now = "zigame.physics.overlap_sphere and overlap_box look at every body there is in the place",
        .before = "zigame.physics.overlap_sphere and overlap_box look at the first 256 bodies in the place, by their numbers, so in a fuller one some are not found",
    },
    .{
        .name = "animations_play_effects",
        .title = "Animation events play effects",
        .since = "1.1.0",
        .now = "an event of an animation called effect:dust or effect:dust@foot.L plays that effect, and the game's scripts hear it as any other",
        .before = "an event of an animation plays nothing whatever it is called: only the game's scripts and reactions hear it",
    },
    .{
        .name = "wear_every_shape",
        .title = "Faces with more than 64 shapes wear them all",
        .since = "1.1.0",
        .now = "a model's clips, its file and a Morph move every shape (morph target) that a part of it has",
        .before = "a model's clips, its file and a Morph move the first 64 shapes (morph targets) of a part, and the ones after those stay as they are; a BlendShapes moves them all",
    },
    .{
        .name = "sounds_end_once",
        .title = "Music and sounds that don't repeat stay over",
        .since = "1.1.0",
        .now = "a Music with looping off is played once, and again when its playing goes off and on, and zigame.audio.set_paused(handle, false) leaves a sound that is over as it is",
        .before = "a Music with looping off begins again at its end while its playing is on, and zigame.audio.set_paused(handle, false) begins a sound that has just ended from the top, so a script that says it every tick has it repeat for ever",
    },
    .{
        .name = "shadows_meet_casters",
        .title = "Shadows meet what throws them",
        .since = "1.1.0",
        .now = "a shadow begins at the foot of what throws it, the sun's sharper there than it was, the edge under a soft sun is as wide as that sun makes it, and neither the sun nor a lamp shines through thin walls and doors; for a sun wider than 3 degrees (1.4 at low) take 3 shadow_cascades at shadow_quality high, or the sun can shine through thin walls as in 1.0",
        .before = "a shadow of the sun begins a little behind what throws it, up to 27 cm on a floor, and the sun shines through walls and doors thinner than about 35 cm, as a point lamp a few metres away does; the edge under a soft sun is up to twice as wide as that sun makes it",
    },
    .{
        .name = "glass_lets_light_in",
        .title = "Glass lets light in",
        .since = "1.1.0",
        .now = "clear glass, a surface with more than half of transmission, throws no shadow: the sun and the lamps shine through it",
        .before = "a surface with transmission throws a solid shadow, as a wall does, in a scene without bounced light",
    },
    .{
        .name = "thin_boxes_are_solid",
        .title = "Thin doors, shelves and table tops are solid",
        .since = "1.1.0",
        .now = "in 3D a box Collider thinner than 10 cm is a body like any other, and so are thin tiles",
        .before = "in 3D a box Collider whose size is under 0.05 in any direction, so thinner than 10 cm, has no body and everything goes through it; a Tilemap with cells or a solid_depth thinner than that has none at all",
    },
    .{
        .name = "shaders_on_every_surface",
        .title = "Your own shaders on terrain and on both sides",
        .since = "1.1.0",
        .now = "a material's own shader is drawn on a Terrain too, in place of its TerrainMaterials, and on both sides of a surface whose material is double_sided",
        .before = "a Terrain is drawn as if its material had no shader of its own, and a surface with such a shader shows its front alone, double_sided or not",
    },
    .{
        .name = "rules_grow_models",
        .title = "Terrain that grows 3D models",
        .since = "1.1.0",
        .now = "a TerrainScatter rule whose mesh is a 3D model grows copies of it, and with solid they stop bodies and rays",
        .before = "a TerrainScatter rule whose mesh is a 3D model grows nothing: none is drawn, and none is in anything's way",
    },
    .{
        .name = "cloth_settles",
        .title = "Clothes hang still and stay on",
        .since = "1.1.0",
        .now = "a Cloth on a figure that stands comes to rest, and skirts over each other hang as before after a fast turn: while the edge a cloth hangs from turns fast, all cloths take two or three times their substeps, up to 24, until it hangs calm again",
        .before = "a Cloth of more than about 600 points never comes quite to rest, and after a fast turn skirts over each other can stay tangled or upside down",
    },
};

/// Which of them a project has. A field for each row, in its order.
pub const Set = struct {
    strict_save_keys: bool = true,
    keep_new_variables: bool = true,
    online_menus: bool = true,
    host_runs_every_scene: bool = true,
    clients_act_at_once: bool = true,
    hear_script_variables: bool = true,
    slow_motion_in_window: bool = true,
    day_events: bool = true,
    scenes_follow_origin: bool = true,
    saves_follow_origin: bool = true,
    even_mouse_look: bool = true,
    sky_follows_origin: bool = true,
    spin_follows_origin: bool = true,
    ground_made_anew: bool = true,
    screens_draw_as_written: bool = true,
    speak_translations: bool = true,
    screens_leave_matches_alone: bool = true,
    plant_every_leg: bool = true,
    overlaps_find_all: bool = true,
    animations_play_effects: bool = true,
    wear_every_shape: bool = true,
    sounds_end_once: bool = true,
    shadows_meet_casters: bool = true,
    glass_lets_light_in: bool = true,
    thin_boxes_are_solid: bool = true,
    shaders_on_every_surface: bool = true,
    rules_grow_models: bool = true,
    cloth_settles: bool = true,
};

comptime {
    const fields = @typeInfo(Set).@"struct".field_names;
    if (fields.len != table.len) @compileError("behaviour.Set has a field for each row of `table`");
    for (fields, table) |field, change| {
        if (!std.mem.eql(u8, field, change.name)) @compileError("behaviour.Set is in `table`'s order: " ++ change.name);
    }
}

/// A test's own rows, in place of the table: until it is set back. No code
/// asks for them, but everything that lists or turns one does.
pub var pretended: []const Change = &.{};

/// Every change this zigame knows.
pub fn rows() []const Change {
    return if (builtin.is_test and pretended.len != 0) pretended else &table;
}

/// What the project behind `manifest` does.
pub fn of(manifest: *const Manifest) Set {
    const said: Said = .in(manifest);
    var set: Set = .{};
    inline for (table) |change| @field(set, change.name) = said.isOn(change);
    return set;
}

/// The change called `name`.
pub fn find(name: []const u8) ?Change {
    for (rows()) |change| if (std.mem.eql(u8, change.name, name)) return change;
    return null;
}

/// What a `project.json` says about it.
pub const Said = struct {
    engine: []const u8,
    block: ?Value = null,

    pub fn in(manifest: *const Manifest) Said {
        return .{ .engine = manifest.engine, .block = manifest.behaviour };
    }

    /// The version whose behaviour it is, where no change is named.
    pub fn version(self: Said) []const u8 {
        const as = self.member(as_key) orelse return self.engine;
        return if (as == .string and isVersion(as.string)) as.string else self.engine;
    }

    pub fn isOn(self: Said, change: Change) bool {
        if (self.member(change.name)) |value| if (value == .bool) return value.bool;
        return has(self.version(), change);
    }

    /// Whether the game is from before `change`: a version did it otherwise
    /// when the game was made.
    pub fn isFromBefore(self: Said, change: Change) bool {
        return !has(self.version(), change);
    }

    /// The changes it does not have. In `arena`.
    pub fn off(self: Said, arena: Allocator) error{OutOfMemory}![]const Change {
        var list: std.ArrayList(Change) = .empty;
        for (rows()) |change| if (!self.isOn(change)) try list.append(arena, change);
        return list.items;
    }

    /// **The block with one change turned `on` or off**, or every one of them
    /// for a null `name`: null when nothing has to be said any more. It borrows
    /// from the old one, and what this zigame does not know in it stays.
    pub fn turned(self: Said, arena: Allocator, name: ?[]const u8, on: bool) error{OutOfMemory}!?Value {
        const wanted = try arena.alloc(bool, rows().len);
        for (rows(), wanted) |change, *slot| {
            slot.* = if (name == null or std.mem.eql(u8, name.?, change.name)) on else self.isOn(change);
        }
        const as = if (self.member(as_key) == null) null else self.version();
        return self.written(arena, self.engine, as, wanted);
    }

    /// **The block of the same project on `engine`**, for it to go on as it
    /// does now: null when it has every change there is.
    pub fn moved(self: Said, arena: Allocator, engine: []const u8) error{OutOfMemory}!?Value {
        const wanted = try arena.alloc(bool, rows().len);
        for (rows(), wanted) |change, *slot| slot.* = self.isOn(change);
        return self.written(arena, engine, self.version(), wanted);
    }

    /// The shortest block that says `wanted`, a bool for each row, in a
    /// project of `engine`: `as` where it is of use, and then only the changes
    /// that are not what the version says.
    fn written(self: Said, arena: Allocator, engine: []const u8, as: ?[]const u8, wanted: []const bool) error{OutOfMemory}!?Value {
        var needs_as = false;
        for (rows(), wanted) |change, on| needs_as = needs_as or on != has(engine, change);
        // A project's `engine` is a person's to write, and may be no version.
        const from = if (needs_as and as != null and isVersion(as.?)) as else null;

        var object: std.json.ObjectMap = .empty;
        if (from) |version_text| try object.put(arena, as_key, .{ .string = version_text });
        for (rows(), wanted) |change, on| {
            if (on != has(from orelse engine, change)) try object.put(arena, change.name, .{ .bool = on });
        }
        if (self.block) |block| if (block == .object) {
            var each = block.object.iterator();
            while (each.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, as_key) or find(entry.key_ptr.*) != null) continue;
                try object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            }
        };
        return if (object.count() == 0) null else .{ .object = object };
    }

    /// What of the block is of no use, a sentence each. In `arena`.
    pub fn problems(self: Said, arena: Allocator) error{OutOfMemory}![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        const block = self.block orelse return list.items;
        if (block != .object) {
            try list.append(arena, "\"behaviour\" is an object, such as { \"as\": \"1.0.0\" }; it is ignored");
            return list.items;
        }
        var each = block.object.iterator();
        while (each.next()) |entry| {
            const name = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            if (std.mem.eql(u8, name, as_key)) {
                if (value == .string and isVersion(value.string)) continue;
                try list.append(arena, try std.fmt.allocPrint(arena, "\"behaviour\": \"as\" is a version of zigame, such as \"1.0.0\"; the project has the behaviour of its engine, {s}", .{self.engine}));
            } else if (find(name) == null) {
                try list.append(arena, try std.fmt.allocPrint(arena, "\"behaviour\": this zigame has nothing called \"{s}\" (`zigame behaviour` lists what it has); it is ignored", .{name}));
            } else if (value != .bool) {
                try list.append(arena, try std.fmt.allocPrint(arena, "\"behaviour\": \"{s}\" is true or false; it is ignored", .{name}));
            }
        }
        return list.items;
    }

    fn member(self: Said, name: []const u8) ?Value {
        const block = self.block orelse return null;
        return if (block == .object) block.object.get(name) else null;
    }
};

/// Whether zigame `version` has `change`. A release candidate has what its
/// release will.
fn has(version: []const u8, change: Change) bool {
    return !formats.isAfter(change.since, version);
}

fn isVersion(text: []const u8) bool {
    _ = std.SemanticVersion.parse(text) catch return false;
    return true;
}

test {
    _ = @import("behaviour_tests.zig");
}
