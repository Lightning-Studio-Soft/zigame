//! **Frame data** — a fighter's moves as data (roadmap Phase 24, docs/FIGHTING.md).
//!
//! A moveset is a plain JSON file (`*.moves.json` under `assets/`): the
//! fighter's health, walk and jump, the hurt and push boxes of each stance,
//! and every move with its command (`236P`), the frames it lasts, the boxes it
//! shows on which frames, what a hit does (damage, hitstun, blockstun,
//! hit-stop, pushback, guard) and the windows it may cancel in.
//!
//! Distances in the file are metres; in memory they are integer `Unit`s
//! (0.1 mm), because the simulation is integer arithmetic end to end — the
//! same bits on every CPU and in the browser. Frames are 1-based as the
//! fighting-game community counts them: frame 1 is the first frame of a move,
//! and a move's startup is the frame its first hit box appears.
const std = @import("std");
const motion = @import("motion.zig");
const moves_format = @import("moves_format.zig");
const formats = @import("../project/formats.zig");

/// A distance: a tenth of a millimetre.
pub const Unit = i32;
/// Units in one metre.
pub const units_per_metre: i32 = 10_000;

/// The largest distance a file may give, in units (1,000 m).
pub const max_units: f64 = 10_000_000;

/// The most health or meter a moveset may have.
pub const max_meter_or_health: i32 = 10_000_000;

/// Metres from the file as `Unit`s (rounded to nearest).
pub fn unitsFromMetres(metres: f64) error{OutOfRange}!Unit {
    const scaled = @round(metres * @as(f64, @floatFromInt(units_per_metre)));
    // ±1,000 m: every sum the match makes of two of these (a box at a
    // position, a walk times three) stays far inside `i32`.
    if (!(scaled >= -max_units and scaled <= max_units)) return error.OutOfRange;
    return @intFromFloat(scaled);
}

/// An axis-aligned box in a fighter's own space: `x` forward from the
/// fighter's origin (mirrored when it faces left), `y` up from its feet;
/// (`x`, `y`) is the corner nearest the origin's back and the ground.
pub const Box = struct {
    x: Unit = 0,
    y: Unit = 0,
    width: Unit = 0,
    height: Unit = 0,
};

/// What a box is for.
pub const BoxKind = enum(u8) {
    /// Where the fighter can be hit.
    hurt,
    /// Where the move hits.
    hit,
    /// The body that keeps two fighters apart.
    push,
    /// Where a throw grabs.
    throw,
};

/// A box shown on frames `first..last` (1-based, inclusive) of a move.
pub const TimedBox = struct {
    first: u16,
    last: u16,
    kind: BoxKind,
    box: Box,
};

/// How a hit must be blocked.
pub const Guard = enum(u8) {
    /// Standing or crouching block.
    mid,
    /// An overhead: standing block only.
    high,
    /// A low: crouching block only.
    low,
    /// Cannot be blocked.
    unblockable,
};

/// What a move does when it connects.
pub const Hit = struct {
    damage: u16 = 0,
    /// Damage through a block.
    chip: u16 = 0,
    /// Frames the defender cannot act after a hit (counted after hit-stop).
    hitstun: u16 = 0,
    /// Frames the defender cannot act after a block.
    blockstun: u16 = 0,
    /// Frames both fighters freeze on contact.
    hitstop: u8 = 8,
    /// Speed the defender slides away at on contact (Units per frame); it
    /// decays by the moveset's friction. At a wall the attacker slides instead.
    pushback: Unit = 0,
    guard: Guard = .mid,
    /// A hit knocks the defender down (a knockdown's length is the moveset's).
    knockdown: bool = false,
    /// Upward speed a hit gives the defender (a launcher), Units per frame.
    launch: Unit = 0,
    /// Meter the attacker gains on hit (half on block).
    meter_gain: u16 = 0,
    /// Frames of the impact look on the fight's cameras when it hits (their
    /// `PostProcess.impact_frames`, the manga flash of a super); 0 is none.
    impact_frames: u8 = 0,
};

/// A move's family: the order commands are tried in and what cancels into what.
pub const Level = enum(u8) { normal, command_normal, special, super, throw };

/// Where a move may start.
pub const Stances = packed struct(u8) {
    standing: bool = false,
    crouching: bool = false,
    airborne: bool = false,
    _padding: u5 = 0,
};

/// When a cancel window applies.
pub const CancelOn = packed struct(u8) {
    hit: bool = false,
    block: bool = false,
    whiff: bool = false,
    _padding: u5 = 0,
};

/// During frames `first..last` a move may be cancelled into any move in
/// `into` (a bit per move index) — when it connected as `on` says.
pub const Cancel = struct {
    first: u16,
    last: u16,
    into: u64,
    on: CancelOn,
};

/// A velocity the move gives the fighter on frames `first..last`
/// (forward-relative `dx`; `dy` up), Units per frame.
pub const TimedVelocity = struct {
    first: u16,
    last: u16,
    dx: Unit = 0,
    dy: Unit = 0,
};

/// Most game frames one pose may be held (`step`).
pub const max_step: u8 = 12;

/// What the fighter's model plays in one state: a clip of its glTF file,
/// and optionally the clip frame it stops at and holds (a KO that ends on
/// the knockdown's lying pose). Frames here are the clip's own at 60 a
/// second — the same numbers as the fight's (docs/FIGHTING.md → "Animation").
pub const ClipRef = struct {
    /// The glTF animation's name.
    name: []const u8,
    /// Hold the clip at this frame once it gets there; 0 plays it to its end.
    hold: u16 = 0,
};

/// **Which clip each state plays** (the moveset's `animation` object). A
/// move plays its own `clip` (its name by default); the stances and the
/// states below play these. Every one is optional: a state the file leaves
/// out plays a clip of its own name, except `landing` (the crouch's clip),
/// `thrown` (the hitstun's) and `ko` (the knockdown's).
pub const Animation = struct {
    /// Game frames each pose is held: 1 is every frame, 2 "on twos", 3 "on
    /// threes". A move's own `step` overrides it.
    step: u8 = 1,
    idle: ClipRef = .{ .name = "idle" },
    walk_forward: ClipRef = .{ .name = "walk_forward" },
    walk_back: ClipRef = .{ .name = "walk_back" },
    crouch: ClipRef = .{ .name = "crouch" },
    jump: ClipRef = .{ .name = "jump" },
    hitstun: ClipRef = .{ .name = "hitstun" },
    blockstun: ClipRef = .{ .name = "blockstun" },
    knockdown: ClipRef = .{ .name = "knockdown" },
    landing: ClipRef = .{ .name = "crouch" },
    thrown: ClipRef = .{ .name = "hitstun" },
    ko: ClipRef = .{ .name = "knockdown" },
};

/// The states an `animation` object names, in the order the parser reads
/// them: the fallbacks (`landing`, `thrown`, `ko`) after the states they
/// fall back to.
pub const animation_states = [_][]const u8{ "idle", "walk_forward", "walk_back", "crouch", "jump", "hitstun", "blockstun", "knockdown", "landing", "thrown", "ko" };

/// Deterministic integer projectile spawned by a move (e.g. fireball).
pub const ProjectileSpec = struct {
    /// 1-based move frame when the projectile spawns (0 = none).
    spawn_frame: u16 = 0,
    /// Forward horizontal speed (Units per frame).
    speed: Unit = 0,
    /// Vertical speed (Units per frame).
    vy: Unit = 0,
    /// Spawn offset from the fighter origin (forward `offset_x`, up `offset_y`).
    offset_x: Unit = 0,
    offset_y: Unit = 0,
    /// Hit box dimensions (centred horizontally on projectile `x`, bottom at `y`).
    width: Unit = 3_000,
    height: Unit = 3_000,
    /// Lifetime in frames.
    lifetime: u16 = 90,
    /// Maximum simultaneous active projectiles from the same fighter.
    max_active: u8 = 1,
    /// Number of hits before the projectile expires (or cancels on clash).
    hits: u8 = 1,
    /// Hit properties applied on contact (inherits the move's `hit` if omitted).
    hit: Hit = .{},
};

/// One move.
pub const Move = struct {
    name: []const u8,
    command: motion.Command,
    /// The command as the file wrote it (`236P`).
    notation: []const u8 = "",
    /// The clip the move plays, frame for frame (its name when the file
    /// gives none).
    clip: []const u8 = "",
    /// Game frames each of its poses is held; 0 is the moveset's `step`.
    step: u8 = 0,
    level: Level = .normal,
    from: Stances = .{ .standing = true },
    /// Frames the move lasts.
    total: u16,
    boxes: []const TimedBox = &.{},
    hit: Hit = .{},
    cancels: []const Cancel = &.{},
    movement: []const TimedVelocity = &.{},
    /// Optional deterministic projectile spawned during the move.
    projectile: ProjectileSpec = .{},
    /// Meter the move spends (a super).
    meter_cost: u16 = 0,
    /// Frames the defender has to tech a throw (both throwing within them
    /// breaks it). Throws only.
    tech_window: u8 = 7,
    /// Frames `first..last` on which nothing can hit the fighter (a reversal's
    /// start); `first` 0 is none.
    invincible_first: u16 = 0,
    invincible_last: u16 = 0,

    /// The clip it plays: `clip`, else its name.
    pub fn clipName(self: Move) []const u8 {
        return if (self.clip.len > 0) self.clip else self.name;
    }

    /// Whether frame `frame` of the move is invincible.
    pub fn invincibleOn(self: Move, frame: u16) bool {
        return self.invincible_first != 0 and frame >= self.invincible_first and frame <= self.invincible_last;
    }

    /// The first frame a hit or throw box appears (0: none) — the move's
    /// startup as fighting games count it.
    pub fn startup(self: Move) u16 {
        var first: u16 = 0;
        for (self.boxes) |timed| {
            if (timed.kind != .hit and timed.kind != .throw) continue;
            if (first == 0 or timed.first < first) first = timed.first;
        }
        return first;
    }

    /// The frames from the first active frame to the last one, inclusive.
    pub fn active(self: Move) u16 {
        const first = self.startup();
        if (first == 0) return 0;
        var last: u16 = first;
        for (self.boxes) |timed| {
            if (timed.kind != .hit and timed.kind != .throw) continue;
            last = @max(last, timed.last);
        }
        return last - first + 1;
    }

    /// Frames after the last active one until the fighter can act again.
    pub fn recovery(self: Move) u16 {
        const first = self.startup();
        if (first == 0) return self.total;
        return self.total - (first + self.active() - 1);
    }

    /// Frame advantage when the move hits (or is blocked) on its first
    /// active frame: the defender's stun minus the attacker's frames left.
    pub fn advantage(self: Move, blocked: bool) i32 {
        const first = self.startup();
        if (first == 0) return 0;
        const stun: i32 = if (blocked) self.hit.blockstun else self.hit.hitstun;
        return stun - @as(i32, self.total - first);
    }
};

/// A stance's boxes: where the fighter is hit and its body.
pub const StanceBoxes = struct {
    hurt: []const Box = &.{},
    push: Box = .{},
};

/// How combo damage falls off.
pub const Scaling = struct {
    /// Hits at full damage before scaling starts.
    full_hits: u16 = 1,
    /// Percent lost per hit after those.
    step: u16 = 10,
    /// The floor, in percent.
    minimum: u16 = 10,

    /// The percent the `hit_number`-th hit of a combo deals (1-based).
    pub fn percent(self: Scaling, hit_number: u16) u16 {
        if (hit_number <= self.full_hits) return 100;
        const lost = @as(u32, hit_number - self.full_hits) * self.step;
        if (lost >= 100 - @as(u32, self.minimum)) return self.minimum;
        return @intCast(100 - lost);
    }
};

/// Button letters in a moveset's commands: the first is bit 0.
pub const max_buttons: usize = 8;
/// Moves in one moveset (a cancel's `into` is a 64-bit set).
pub const max_moves: usize = 64;

/// **A whole fighter.** Owned by the arena it was parsed into.
pub const Moveset = struct {
    name: []const u8,
    health: i32 = 1000,
    /// Meter at most (supers spend it).
    meter_max: i32 = 1000,
    walk_forward: Unit = 350,
    walk_back: Unit = 280,
    jump_velocity: Unit = 1200,
    jump_forward: Unit = 300,
    gravity: Unit = 45,
    /// How fast pushback slides stop (Units per frame, per frame).
    friction: Unit = 10,
    /// Frames on the floor after a knockdown before getting up.
    knockdown_frames: u16 = 40,
    /// Frames of landing recovery after a jump.
    landing_frames: u16 = 3,
    standing: StanceBoxes = .{},
    crouching: StanceBoxes = .{},
    airborne: StanceBoxes = .{},
    scaling: Scaling = .{},
    /// The command letters, in bit order (`"LMHS"`).
    buttons: []const u8 = "LMHS",
    /// The input-map action each letter reads, in the same order
    /// (`["light", "medium", "heavy", "special"]`); see `actionFor`.
    actions: []const []const u8 = &.{},
    /// The clips the model plays in each state, and how many frames a pose holds.
    animation: Animation = .{},
    moves: []const Move = &.{},
    /// Move indices in the order commands are tried: supers, then specials,
    /// then throws, then normals; within a level, longer commands first.
    order: []const u8 = &.{},

    /// The index of the move named `name`.
    pub fn find(self: *const Moveset, name: []const u8) ?u8 {
        for (self.moves, 0..) |move, index| {
            if (std.mem.eql(u8, move.name, name)) return @intCast(index);
        }
        return null;
    }

    /// The input-map action button `index` (a letter's bit position) reads:
    /// the file's `actions`, else `light`/`medium`/`heavy`/`special`/`punch`/
    /// `kick` for L/M/H/S/P/K, else the letter in lower case.
    pub fn actionFor(self: *const Moveset, index: usize, scratch: *[1]u8) []const u8 {
        if (index < self.actions.len) return self.actions[index];
        const letter = self.buttons[index];
        return switch (letter) {
            'L' => "light",
            'M' => "medium",
            'H' => "heavy",
            'S' => "special",
            'P' => "punch",
            'K' => "kick",
            else => blk: {
                scratch[0] = std.ascii.toLower(letter);
                break :blk scratch[0..1];
            },
        };
    }

    /// The bit a command letter stands for.
    pub fn buttonBit(self: *const Moveset, letter: u8) ?motion.Buttons {
        const index = std.mem.indexOfScalar(u8, self.buttons, letter) orelse return null;
        return @as(motion.Buttons, 1) << @intCast(index);
    }
};

/// Why a moveset file was refused, with where.
pub const Diagnostic = struct {
    /// `moves[3].boxes[1]`-style path into the file.
    path: [96]u8 = @splat(0),
    path_len: u8 = 0,
    message: [160]u8 = @splat(0),
    message_len: u8 = 0,

    pub fn pathText(self: *const Diagnostic) []const u8 {
        return self.path[0..self.path_len];
    }
    pub fn messageText(self: *const Diagnostic) []const u8 {
        return self.message[0..self.message_len];
    }

    fn set(self: *Diagnostic, path: []const u8, comptime format: []const u8, args: anytype) void {
        const path_len = @min(path.len, self.path.len);
        @memcpy(self.path[0..path_len], path[0..path_len]);
        self.path_len = @intCast(path_len);
        const written = std.fmt.bufPrint(&self.message, format, args) catch self.message[0..];
        self.message_len = @intCast(written.len);
    }
};

pub const ParseError = error{ InvalidMoveset, OutOfMemory };

/// Largest moveset JSON `parse` accepts.
pub const max_bytes: usize = 512 * 1024;

/// **Parse a moveset** from JSON into `arena` (everything it returns lives
/// there). On `error.InvalidMoveset`, `diagnostic` names the place and why.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diagnostic: *Diagnostic) ParseError!Moveset {
    if (text.len > max_bytes) {
        diagnostic.set("", "moveset file exceeds {d} bytes", .{max_bytes});
        return error.InvalidMoveset;
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.set("", "not JSON ({s})", .{@errorName(err)});
            return error.InvalidMoveset;
        },
    };
    const document = formats.today(arena, .moves, root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diagnostic.set("", "{s}", .{formats.why(&words, .moves, root, err)});
        return error.InvalidMoveset;
    };
    var reader: Reader = .{ .arena = arena, .diagnostic = diagnostic };
    return reader.moveset(document);
}

const Reader = struct {
    arena: std.mem.Allocator,
    diagnostic: *Diagnostic,
    path: [96]u8 = @splat(0),
    path_len: usize = 0,

    fn fail(self: *Reader, comptime format: []const u8, args: anytype) ParseError {
        self.diagnostic.set(self.path[0..self.path_len], format, args);
        return error.InvalidMoveset;
    }

    /// Push a path segment; returns the old length to pop back to.
    fn enter(self: *Reader, comptime format: []const u8, args: anytype) usize {
        const saved = self.path_len;
        const separator: []const u8 = if (saved == 0 or format[0] == '[') "" else ".";
        const written = std.fmt.bufPrint(self.path[saved..], "{s}" ++ format, .{separator} ++ args) catch return saved;
        self.path_len += written.len;
        return saved;
    }

    fn leave(self: *Reader, saved: usize) void {
        self.path_len = saved;
    }

    fn object(self: *Reader, value: std.json.Value) ParseError!std.json.ObjectMap {
        return switch (value) {
            .object => |map| map,
            else => self.fail("expected an object", .{}),
        };
    }

    fn array(self: *Reader, value: std.json.Value) ParseError![]const std.json.Value {
        return switch (value) {
            .array => |list| list.items,
            else => self.fail("expected an array", .{}),
        };
    }

    fn number(self: *Reader, value: std.json.Value) ParseError!f64 {
        return switch (value) {
            .integer => |whole| @floatFromInt(whole),
            .float => |float| float,
            else => self.fail("expected a number", .{}),
        };
    }

    fn integer(self: *Reader, comptime T: type, value: std.json.Value) ParseError!T {
        const raw: i64 = switch (value) {
            .integer => |whole| whole,
            else => return self.fail("expected a whole number", .{}),
        };
        return std.math.cast(T, raw) orelse self.fail("{d} is out of range", .{raw});
    }

    fn units(self: *Reader, value: std.json.Value) ParseError!Unit {
        return unitsFromMetres(try self.number(value)) catch self.fail("distance out of range", .{});
    }

    fn string(self: *Reader, value: std.json.Value) ParseError![]const u8 {
        return switch (value) {
            .string => |text| text,
            else => self.fail("expected a string", .{}),
        };
    }

    /// `[x, y, width, height]` in metres.
    fn box(self: *Reader, value: std.json.Value) ParseError!Box {
        const items = try self.array(value);
        if (items.len != 4) return self.fail("a box is [x, y, width, height]", .{});
        const result: Box = .{
            .x = try self.units(items[0]),
            .y = try self.units(items[1]),
            .width = try self.units(items[2]),
            .height = try self.units(items[3]),
        };
        if (result.width <= 0 or result.height <= 0) return self.fail("a box needs a positive width and height", .{});
        return result;
    }

    /// `[first, last]`, 1-based and inside `total`.
    fn frames(self: *Reader, value: std.json.Value, total: u16) ParseError![2]u16 {
        const items = try self.array(value);
        if (items.len != 2) return self.fail("frames are [first, last]", .{});
        const first = try self.integer(u16, items[0]);
        const last = try self.integer(u16, items[1]);
        if (first < 1 or last < first) return self.fail("frames [{d}, {d}] are not a 1-based range", .{ first, last });
        if (last > total) return self.fail("frame {d} is past the move's {d} frames", .{ last, total });
        return .{ first, last };
    }

    fn stanceBoxes(self: *Reader, value: std.json.Value) ParseError!StanceBoxes {
        const map = try self.object(value);
        var result: StanceBoxes = .{};
        if (moves_format.value(map, .stance, "hurt")) |hurt_value| {
            const saved = self.enter("hurt", .{});
            const items = try self.array(hurt_value);
            const boxes = try self.arena.alloc(Box, items.len);
            for (items, 0..) |item, index| {
                const inner = self.enter("[{d}]", .{index});
                boxes[index] = try self.box(item);
                self.leave(inner);
            }
            result.hurt = boxes;
            self.leave(saved);
        }
        if (moves_format.value(map, .stance, "push")) |push_value| {
            const saved = self.enter("push", .{});
            result.push = try self.box(push_value);
            self.leave(saved);
        }
        return result;
    }

    fn moveset(self: *Reader, root: std.json.Value) ParseError!Moveset {
        const map = try self.object(root);
        var result: Moveset = .{ .name = "" };
        if (moves_format.value(map, .moveset, "name")) |value| result.name = try self.string(value);
        if (moves_format.value(map, .moveset, "health")) |value| result.health = try self.field(i32, "health", value);
        if (moves_format.value(map, .moveset, "meter_max")) |value| result.meter_max = try self.field(i32, "meter_max", value);
        // Health and meter are added to and taken from every hit: bounded so
        // no sum of them can leave `i32` (2026-11-18).
        if (result.health < 1 or result.health > max_meter_or_health) return self.fail("health is 1 to {d}", .{max_meter_or_health});
        if (result.meter_max < 0 or result.meter_max > max_meter_or_health) return self.fail("meter_max is 0 to {d}", .{max_meter_or_health});
        if (moves_format.value(map, .moveset, "walk_forward")) |value| result.walk_forward = try self.distance("walk_forward", value);
        if (moves_format.value(map, .moveset, "walk_back")) |value| result.walk_back = try self.distance("walk_back", value);
        if (moves_format.value(map, .moveset, "jump_velocity")) |value| result.jump_velocity = try self.distance("jump_velocity", value);
        if (moves_format.value(map, .moveset, "jump_forward")) |value| result.jump_forward = try self.distance("jump_forward", value);
        if (moves_format.value(map, .moveset, "gravity")) |value| result.gravity = try self.distance("gravity", value);
        if (moves_format.value(map, .moveset, "friction")) |value| result.friction = try self.distance("friction", value);
        if (result.gravity < 0) return self.fail("gravity pulls down: it is 0 or more", .{});
        if (result.friction < 0) return self.fail("friction slows: it is 0 or more", .{});
        if (moves_format.value(map, .moveset, "knockdown_frames")) |value| result.knockdown_frames = try self.field(u16, "knockdown_frames", value);
        if (moves_format.value(map, .moveset, "landing_frames")) |value| result.landing_frames = try self.field(u16, "landing_frames", value);
        inline for (.{ "standing", "crouching", "airborne" }) |stance| {
            if (moves_format.value(map, .moveset, stance)) |value| {
                const saved = self.enter(stance, .{});
                @field(result, stance) = try self.stanceBoxes(value);
                self.leave(saved);
            }
        }
        if (moves_format.value(map, .moveset, "scaling")) |value| {
            const saved = self.enter("scaling", .{});
            const scaling_map = try self.object(value);
            if (moves_format.value(scaling_map, .scaling, "full_hits")) |item| result.scaling.full_hits = try self.field(u16, "full_hits", item);
            if (moves_format.value(scaling_map, .scaling, "step")) |item| result.scaling.step = try self.field(u16, "step", item);
            if (moves_format.value(scaling_map, .scaling, "minimum")) |item| result.scaling.minimum = try self.field(u16, "minimum", item);
            if (result.scaling.minimum > 100) return self.fail("minimum is a percent (0-100)", .{});
            self.leave(saved);
        }
        if (moves_format.value(map, .moveset, "buttons")) |value| {
            const saved = self.enter("buttons", .{});
            const letters = try self.string(value);
            if (letters.len == 0 or letters.len > max_buttons) return self.fail("1 to {d} button letters", .{max_buttons});
            for (letters, 0..) |letter, index| {
                if (!std.ascii.isUpper(letter)) return self.fail("button letters are capitals, not '{c}'", .{letter});
                if (std.mem.indexOfScalar(u8, letters[0..index], letter) != null) return self.fail("'{c}' is listed twice", .{letter});
            }
            result.buttons = letters;
            self.leave(saved);
        }
        if (moves_format.value(map, .moveset, "actions")) |value| {
            const saved = self.enter("actions", .{});
            const items = try self.array(value);
            if (items.len != result.buttons.len) return self.fail("one action per button letter: {d} letters, {d} actions", .{ result.buttons.len, items.len });
            const names = try self.arena.alloc([]const u8, items.len);
            for (items, 0..) |item, index| {
                const inner = self.enter("[{d}]", .{index});
                names[index] = try self.string(item);
                if (names[index].len == 0 or names[index].len > 31) return self.fail("an action name is 1 to 31 bytes", .{});
                self.leave(inner);
            }
            result.actions = names;
            self.leave(saved);
        }
        if (moves_format.value(map, .moveset, "animation")) |value| {
            const saved = self.enter("animation", .{});
            result.animation = try self.animation(value);
            self.leave(saved);
        }
        const moves_value = moves_format.value(map, .moveset, "moves") orelse return result;
        const saved = self.enter("moves", .{});
        const items = try self.array(moves_value);
        if (items.len > max_moves) return self.fail("at most {d} moves", .{max_moves});
        const moves = try self.arena.alloc(Move, items.len);
        // Names first, so a cancel may name a move listed after it.
        for (items, 0..) |item, index| {
            const inner = self.enter("[{d}]", .{index});
            const move_map = try self.object(item);
            const name_value = moves_format.value(move_map, .move, "name") orelse return self.fail("a move needs a name", .{});
            moves[index] = .{ .name = try self.string(name_value), .command = .{ .steps = &.{}, .buttons = 0 }, .total = 0 };
            if (moves_format.value(move_map, .move, "level")) |level_value| moves[index].level = try self.level(level_value);
            for (moves[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, moves[index].name)) return self.fail("a second move named \"{s}\"", .{earlier.name});
            }
            self.leave(inner);
        }
        result.moves = moves;
        for (items, 0..) |item, index| {
            const inner = self.enter("[{d}]", .{index});
            moves[index] = try self.move(&result, item, moves[index].name);
            self.leave(inner);
        }
        self.leave(saved);
        result.order = try self.commandOrder(moves);
        return result;
    }

    /// The `animation` object: `step`, and a clip per state — a name, or
    /// `{"clip": name, "hold": frame}`. A state it leaves out keeps its
    /// default, and the fallbacks follow the state they fall back to.
    fn animation(self: *Reader, value: std.json.Value) ParseError!Animation {
        const map = try self.object(value);
        var result: Animation = .{};
        var keys = map.iterator();
        while (keys.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!moves_format.Object.animation.has(key)) {
                return self.fail("\"{s}\" is not a state (step, idle, walk_forward, walk_back, crouch, jump, hitstun, blockstun, knockdown, landing, thrown, ko)", .{key});
            }
        }
        if (moves_format.value(map, .animation, "step")) |item| result.step = try self.stepValue(item);
        inline for (animation_states) |state| {
            if (moves_format.value(map, .animation, state)) |item| {
                const saved = self.enter(state, .{});
                @field(result, state) = try self.clipRef(item);
                self.leave(saved);
            } else {
                // A fallback takes whatever the state it follows resolved to.
                if (comptime std.mem.eql(u8, state, "landing")) result.landing = result.crouch;
                if (comptime std.mem.eql(u8, state, "thrown")) result.thrown = result.hitstun;
                if (comptime std.mem.eql(u8, state, "ko")) result.ko = result.knockdown;
            }
        }
        return result;
    }

    fn clipRef(self: *Reader, value: std.json.Value) ParseError!ClipRef {
        switch (value) {
            .string => |text| return .{ .name = try self.clipName(text) },
            .object => |map| {
                const clip_value = moves_format.value(map, .clip, "clip") orelse return self.fail("a clip object needs \"clip\": the animation's name", .{});
                var result: ClipRef = .{ .name = try self.clipName(try self.string(clip_value)) };
                if (moves_format.value(map, .clip, "hold")) |hold_value| result.hold = try self.field(u16, "hold", hold_value);
                return result;
            },
            else => return self.fail("a clip is an animation's name, or {{\"clip\": name, \"hold\": frame}}", .{}),
        }
    }

    fn clipName(self: *Reader, text: []const u8) ParseError![]const u8 {
        // The Animator keeps 63 bytes of a clip's name.
        if (text.len == 0 or text.len > 63) return self.fail("a clip name is 1 to 63 bytes", .{});
        return text;
    }

    fn stepValue(self: *Reader, value: std.json.Value) ParseError!u8 {
        const saved = self.enter("step", .{});
        defer self.leave(saved);
        const step = try self.integer(u8, value);
        if (step < 1 or step > max_step) return self.fail("step is how many frames a pose holds, 1 to {d}", .{max_step});
        return step;
    }

    fn level(self: *Reader, value: std.json.Value) ParseError!Level {
        const saved = self.enter("level", .{});
        defer self.leave(saved);
        const text = try self.string(value);
        return std.meta.stringToEnum(Level, text) orelse self.fail("level is normal, command_normal, special, super or throw, not \"{s}\"", .{text});
    }

    fn field(self: *Reader, comptime T: type, comptime name: []const u8, value: std.json.Value) ParseError!T {
        const saved = self.enter(name, .{});
        defer self.leave(saved);
        return self.integer(T, value);
    }

    fn distance(self: *Reader, comptime name: []const u8, value: std.json.Value) ParseError!Unit {
        const saved = self.enter(name, .{});
        defer self.leave(saved);
        return self.units(value);
    }

    fn move(self: *Reader, set: *const Moveset, value: std.json.Value, name: []const u8) ParseError!Move {
        const map = try self.object(value);
        var result: Move = .{ .name = name, .command = .{ .steps = &.{}, .buttons = 0 }, .total = 0 };

        const frames_value = moves_format.value(map, .move, "frames") orelse return self.fail("a move needs \"frames\" (how long it lasts)", .{});
        result.total = try self.field(u16, "frames", frames_value);
        if (result.total == 0) return self.fail("a move lasts at least one frame", .{});

        const command_value = moves_format.value(map, .move, "command") orelse return self.fail("a move needs a \"command\" (e.g. \"236P\")", .{});
        {
            const saved = self.enter("command", .{});
            const notation = try self.string(command_value);
            result.notation = notation;
            const steps = try self.arena.alloc(motion.Step, 8);
            result.command = motion.parse(notation, steps, set) catch |err| switch (err) {
                error.BadCommand => return self.fail("\"{s}\" is not a command (numpad directions, then button letters from \"{s}\")", .{ notation, set.buttons }),
                error.TooManySteps => return self.fail("\"{s}\" has more than 8 steps", .{notation}),
            };
            self.leave(saved);
        }

        if (moves_format.value(map, .move, "level")) |level_value| result.level = try self.level(level_value);
        if (moves_format.value(map, .move, "from")) |from_value| {
            const saved = self.enter("from", .{});
            result.from = .{};
            for (try self.array(from_value)) |item| {
                const text = try self.string(item);
                if (std.mem.eql(u8, text, "standing")) result.from.standing = true else if (std.mem.eql(u8, text, "crouching")) result.from.crouching = true else if (std.mem.eql(u8, text, "airborne")) result.from.airborne = true else return self.fail("from lists standing, crouching or airborne, not \"{s}\"", .{text});
            }
            // A move that can start from nowhere can never be measured or
            // played (`fighter_frames` waited for it forever).
            if (!result.from.standing and !result.from.crouching and !result.from.airborne) return self.fail("from lists at least one of standing, crouching or airborne", .{});
            self.leave(saved);
        }
        if (moves_format.value(map, .move, "meter_cost")) |item| result.meter_cost = try self.field(u16, "meter_cost", item);
        if (moves_format.value(map, .move, "tech_window")) |item| result.tech_window = try self.field(u8, "tech_window", item);
        if (moves_format.value(map, .move, "clip")) |item| {
            const saved = self.enter("clip", .{});
            result.clip = try self.clipName(try self.string(item));
            self.leave(saved);
        }
        if (moves_format.value(map, .move, "step")) |item| result.step = try self.stepValue(item);
        if (moves_format.value(map, .move, "invincible")) |item| {
            const saved = self.enter("invincible", .{});
            const range = try self.frames(item, result.total);
            result.invincible_first = range[0];
            result.invincible_last = range[1];
            self.leave(saved);
        }

        if (moves_format.value(map, .move, "boxes")) |boxes_value| {
            const saved = self.enter("boxes", .{});
            const items = try self.array(boxes_value);
            const boxes = try self.arena.alloc(TimedBox, items.len);
            for (items, 0..) |item, index| {
                const inner = self.enter("[{d}]", .{index});
                const box_map = try self.object(item);
                const range_value = moves_format.value(box_map, .box, "frames") orelse return self.fail("a box needs \"frames\": [first, last]", .{});
                const range = try self.frames(range_value, result.total);
                const kind_value = moves_format.value(box_map, .box, "kind") orelse return self.fail("a box needs a \"kind\" (hit, hurt, push, throw)", .{});
                const kind_text = try self.string(kind_value);
                const kind = std.meta.stringToEnum(BoxKind, kind_text) orelse return self.fail("kind is hit, hurt, push or throw, not \"{s}\"", .{kind_text});
                const box_value = moves_format.value(box_map, .box, "box") orelse return self.fail("a box needs \"box\": [x, y, width, height]", .{});
                boxes[index] = .{ .first = range[0], .last = range[1], .kind = kind, .box = try self.box(box_value) };
                self.leave(inner);
            }
            result.boxes = boxes;
            self.leave(saved);
        }
        if (result.level == .throw) {
            for (result.boxes) |timed| {
                if (timed.kind == .hit) return self.fail("a throw grabs with \"throw\" boxes, not \"hit\" ones", .{});
            }
        }

        if (moves_format.value(map, .move, "hit")) |hit_value| {
            const saved = self.enter("hit", .{});
            result.hit = try self.parseHit(hit_value);
            self.leave(saved);
        }

        if (moves_format.value(map, .move, "projectile")) |proj_value| {
            const saved = self.enter("projectile", .{});
            const proj_map = try self.object(proj_value);
            const frame_value = moves_format.value(proj_map, .projectile, "frame") orelse return self.fail("projectile needs \"frame\" (1-based spawn frame)", .{});
            const spawn_frame = try self.field(u16, "frame", frame_value);
            if (spawn_frame < 1 or spawn_frame > result.total) return self.fail("projectile frame {d} is outside 1..{d}", .{ spawn_frame, result.total });
            var spec = ProjectileSpec{
                .spawn_frame = spawn_frame,
                .hit = result.hit,
            };
            if (moves_format.value(proj_map, .projectile, "speed")) |item| spec.speed = try self.distance("speed", item);
            if (moves_format.value(proj_map, .projectile, "vy")) |item| spec.vy = try self.distance("vy", item);
            if (moves_format.value(proj_map, .projectile, "offset")) |item| {
                const off_saved = self.enter("offset", .{});
                const pair = try self.array(item);
                if (pair.len != 2) return self.fail("offset is [x, y]", .{});
                spec.offset_x = try self.units(pair[0]);
                spec.offset_y = try self.units(pair[1]);
                self.leave(off_saved);
            }
            if (moves_format.value(proj_map, .projectile, "size")) |item| {
                const size_saved = self.enter("size", .{});
                const pair = try self.array(item);
                if (pair.len != 2) return self.fail("size is [width, height]", .{});
                spec.width = try self.units(pair[0]);
                spec.height = try self.units(pair[1]);
                if (spec.width <= 0 or spec.height <= 0) return self.fail("size must be positive", .{});
                self.leave(size_saved);
            }
            if (moves_format.value(proj_map, .projectile, "lifetime")) |item| spec.lifetime = @max(try self.field(u16, "lifetime", item), 1);
            if (moves_format.value(proj_map, .projectile, "max_active")) |item| spec.max_active = @max(try self.field(u8, "max_active", item), 1);
            if (moves_format.value(proj_map, .projectile, "hits")) |item| spec.hits = @max(try self.field(u8, "hits", item), 1);
            if (moves_format.value(proj_map, .projectile, "hit")) |item| {
                const hit_saved = self.enter("hit", .{});
                spec.hit = try self.parseHit(item);
                self.leave(hit_saved);
            }
            result.projectile = spec;
            self.leave(saved);
        }

        if (moves_format.value(map, .move, "movement")) |movement_value| {
            const saved = self.enter("movement", .{});
            const items = try self.array(movement_value);
            const list = try self.arena.alloc(TimedVelocity, items.len);
            for (items, 0..) |item, index| {
                const inner = self.enter("[{d}]", .{index});
                const velocity_map = try self.object(item);
                const range_value = moves_format.value(velocity_map, .movement, "frames") orelse return self.fail("movement needs \"frames\": [first, last]", .{});
                const range = try self.frames(range_value, result.total);
                list[index] = .{ .first = range[0], .last = range[1] };
                if (moves_format.value(velocity_map, .movement, "dx")) |dx| list[index].dx = try self.distance("dx", dx);
                if (moves_format.value(velocity_map, .movement, "dy")) |dy| list[index].dy = try self.distance("dy", dy);
                self.leave(inner);
            }
            result.movement = list;
            self.leave(saved);
        }

        if (moves_format.value(map, .move, "cancels")) |cancels_value| {
            const saved = self.enter("cancels", .{});
            const items = try self.array(cancels_value);
            const list = try self.arena.alloc(Cancel, items.len);
            for (items, 0..) |item, index| {
                const inner = self.enter("[{d}]", .{index});
                list[index] = try self.cancel(set, item, result.total);
                self.leave(inner);
            }
            result.cancels = list;
            self.leave(saved);
        }
        return result;
    }

    fn parseHit(self: *Reader, hit_value: std.json.Value) ParseError!Hit {
        var hit = Hit{};
        const hit_map = try self.object(hit_value);
        inline for (.{ "damage", "chip", "hitstun", "blockstun", "meter_gain" }) |name_field| {
            if (moves_format.value(hit_map, .hit, name_field)) |item| @field(hit, name_field) = try self.field(u16, name_field, item);
        }
        if (moves_format.value(hit_map, .hit, "hitstop")) |item| hit.hitstop = try self.field(u8, "hitstop", item);
        if (moves_format.value(hit_map, .hit, "impact_frames")) |item| hit.impact_frames = try self.field(u8, "impact_frames", item);
        if (moves_format.value(hit_map, .hit, "pushback")) |item| hit.pushback = try self.distance("pushback", item);
        if (moves_format.value(hit_map, .hit, "launch")) |item| hit.launch = try self.distance("launch", item);
        if (moves_format.value(hit_map, .hit, "knockdown")) |item| {
            hit.knockdown = switch (item) {
                .bool => |flag| flag,
                else => return self.fail("knockdown is true or false", .{}),
            };
        }
        if (moves_format.value(hit_map, .hit, "guard")) |item| {
            const text = try self.string(item);
            hit.guard = std.meta.stringToEnum(Guard, text) orelse return self.fail("guard is mid, high, low or unblockable, not \"{s}\"", .{text});
        }
        return hit;
    }

    fn cancel(self: *Reader, set: *const Moveset, value: std.json.Value, total: u16) ParseError!Cancel {
        const map = try self.object(value);
        const range_value = moves_format.value(map, .cancel, "frames") orelse return self.fail("a cancel needs \"frames\": [first, last]", .{});
        const range = try self.frames(range_value, total);
        var result: Cancel = .{ .first = range[0], .last = range[1], .into = 0, .on = .{ .hit = true, .block = true } };
        const into_value = moves_format.value(map, .cancel, "into") orelse return self.fail("a cancel needs \"into\": move names or levels", .{});
        {
            const saved = self.enter("into", .{});
            for (try self.array(into_value)) |item| {
                const text = try self.string(item);
                if (std.meta.stringToEnum(Level, text)) |named| {
                    // Every move's level was read in the first pass.
                    for (set.moves, 0..) |candidate, index| {
                        if (candidate.level == named) result.into |= @as(u64, 1) << @intCast(index);
                    }
                } else if (set.find(text)) |index| {
                    result.into |= @as(u64, 1) << @intCast(index);
                } else return self.fail("no move or level named \"{s}\"", .{text});
            }
            self.leave(saved);
        }
        if (moves_format.value(map, .cancel, "on")) |on_value| {
            const saved = self.enter("on", .{});
            result.on = .{};
            for (try self.array(on_value)) |item| {
                const text = try self.string(item);
                if (std.mem.eql(u8, text, "hit")) result.on.hit = true else if (std.mem.eql(u8, text, "block")) result.on.block = true else if (std.mem.eql(u8, text, "whiff")) result.on.whiff = true else return self.fail("on lists hit, block or whiff, not \"{s}\"", .{text});
            }
            self.leave(saved);
        }
        return result;
    }

    fn commandOrder(self: *Reader, moves: []Move) ParseError![]const u8 {
        const order = try self.arena.alloc(u8, moves.len);
        for (order, 0..) |*slot, index| slot.* = @intCast(index);
        std.sort.pdq(u8, order, moves, commandBefore);
        return order;
    }
};

/// Supers before specials before throws before command normals before
/// normals; a longer command first; then file order (stable, deterministic).
fn commandBefore(moves: []Move, left: u8, right: u8) bool {
    const left_move = moves[left];
    const right_move = moves[right];
    const left_rank = levelRank(left_move.level);
    const right_rank = levelRank(right_move.level);
    if (left_rank != right_rank) return left_rank < right_rank;
    if (left_move.command.steps.len != right_move.command.steps.len) return left_move.command.steps.len > right_move.command.steps.len;
    return left < right;
}

fn levelRank(level: Level) u8 {
    return switch (level) {
        .super => 0,
        .special => 1,
        .throw => 2,
        .command_normal => 3,
        .normal => 4,
    };
}

test {
    _ = @import("frame_data_tests.zig");
}

/// A key in the file that the format does not have.
pub const UnknownKey = struct {
    /// `moves[3].hit`-style path to the object holding it (empty: the file).
    path: []const u8,
    key: []const u8,
    /// The closest key the object has, when one is close.
    suggestion: ?[]const u8,
};

/// **The keys of a moveset the format does not have**, each with where it is
/// and the closest known key: `"startpu"` is silently the default, so `check`
/// shows it as a warning. The file still loads exactly as `parse` reads it. The
/// known keys are `moves_format`'s lists, the one place they are written.
/// Text that is not JSON, or not an object, gives none: `parse` refuses it.
pub fn unknownKeys(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const UnknownKey {
    if (text.len > max_bytes) return &.{};
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const document = formats.today(arena, .moves, root) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
    var found: std.ArrayList(UnknownKey) = .empty;
    try scanKeys(arena, &found, .moveset, document, "");
    return found.items;
}

fn childPath(arena: std.mem.Allocator, path: []const u8, key: []const u8, index: ?usize) error{OutOfMemory}![]const u8 {
    const dot: []const u8 = if (path.len == 0) "" else ".";
    if (index) |at| return std.fmt.allocPrint(arena, "{s}{s}{s}[{d}]", .{ path, dot, key, at });
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ path, dot, key });
}

fn scanKeys(arena: std.mem.Allocator, found: *std.ArrayList(UnknownKey), object: moves_format.Object, value: std.json.Value, path: []const u8) error{OutOfMemory}!void {
    const map = switch (value) {
        .object => |map| map,
        else => return,
    };
    var it = map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!object.has(key)) {
            try found.append(arena, .{ .path = path, .key = key, .suggestion = closestKey(object, key) });
            continue;
        }
        const inner = entry.value_ptr.*;
        const child: ?moves_format.Object, const listed: bool = switch (object) {
            .moveset => if (std.mem.eql(u8, key, "standing") or std.mem.eql(u8, key, "crouching") or std.mem.eql(u8, key, "airborne"))
                .{ .stance, false }
            else if (std.mem.eql(u8, key, "scaling")) .{ .scaling, false } else if (std.mem.eql(u8, key, "animation")) .{ .animation, false } else if (std.mem.eql(u8, key, "moves")) .{ .move, true } else .{ null, false },
            .animation => if (std.mem.eql(u8, key, "step")) .{ null, false } else .{ .clip, false },
            .move => if (std.mem.eql(u8, key, "boxes")) .{ .box, true } else if (std.mem.eql(u8, key, "hit")) .{ .hit, false } else if (std.mem.eql(u8, key, "projectile")) .{ .projectile, false } else if (std.mem.eql(u8, key, "movement")) .{ .movement, true } else if (std.mem.eql(u8, key, "cancels")) .{ .cancel, true } else .{ null, false },
            .projectile => if (std.mem.eql(u8, key, "hit")) .{ .hit, false } else .{ null, false },
            else => .{ null, false },
        };
        const kind = child orelse continue;
        if (listed) {
            const items = switch (inner) {
                .array => |list| list.items,
                else => continue,
            };
            for (items, 0..) |item, index| try scanKeys(arena, found, kind, item, try childPath(arena, path, key, index));
        } else {
            try scanKeys(arena, found, kind, inner, try childPath(arena, path, key, null));
        }
    }
}

/// The key of `object` nearest to `key`, when it is a typo away: within a third
/// of its length (at least one edit), or the same letters in another case.
fn closestKey(object: moves_format.Object, key: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (object.keys()) |known| {
        const distance = editDistance(known.name, key);
        if (distance >= best_distance) continue;
        if (distance > @max(1, known.name.len / 3)) continue;
        best = known.name;
        best_distance = distance;
    }
    return best;
}

/// Edits between two keys, case ignored (keys are short, at most 24 bytes).
fn editDistance(a: []const u8, b: []const u8) usize {
    const limit = 32;
    if (a.len >= limit or b.len >= limit) return std.math.maxInt(usize);
    var row: [limit]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 0..) |ca, i| {
        var diagonal = row[0];
        row[0] = i + 1;
        for (b, 0..) |cb, j| {
            const up = row[j + 1];
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            row[j + 1] = @min(@min(row[j] + 1, up + 1), diagonal + cost);
            diagonal = up;
        }
    }
    return row[b.len];
}
