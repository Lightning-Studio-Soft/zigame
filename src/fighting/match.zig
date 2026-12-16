//! **A match** — two fighters stepped one frame at a time (roadmap Phase 24,
//! docs/FIGHTING.md → "The simulation").
//!
//! `Match` is a plain value: two `Fighter`s (state + input buffer), the
//! stage, the hit-stop both are frozen in, the frame. Copying it saves it and
//! assigning it back restores it, which is all rollback needs; `digest` folds
//! every field that decides the next frame. Integers only (`frame_data.Unit`
//! is 0.1 mm): the same bits on every machine and in the browser.
//!
//! One frame, in order: record each fighter's input (relative to the way it
//! faced) → if hit-stop is on, count it down and stop → each fighter decides
//! (start a move, cancel, walk, crouch, jump) → each advances (move frame,
//! velocities, gravity, landing, stun) → hits, blocks and throws resolve for
//! both at once (trades) → push boxes separate, the stage clamps → finished
//! moves and stuns settle to neutral → fighters on the ground face each other.
const std = @import("std");
const motion = @import("motion.zig");
const frame_data = @import("frame_data.zig");

const Unit = frame_data.Unit;
const Moveset = frame_data.Moveset;
const Move = frame_data.Move;
const Box = frame_data.Box;

/// No move running.
pub const no_move: u8 = 0xff;

/// What a fighter is doing.
pub const Action = enum(u8) {
    idle,
    walk_forward,
    walk_back,
    crouch,
    jump,
    attack,
    hitstun,
    blockstun,
    knockdown,
    landing,
    /// Held by a throw, waiting out the tech window.
    thrown,
    ko,
};

/// How the running move has connected.
pub const Contact = enum(u8) { none, hit, block };

/// One fighter's whole state. No pointers: its moveset is the match's.
pub const State = struct {
    /// Ground position of the fighter's origin.
    x: Unit = 0,
    /// Height above the floor.
    y: Unit = 0,
    /// World-space velocity (a jump, a move's movement).
    vx: Unit = 0,
    vy: Unit = 0,
    /// Pushback slide, world space; decays by the moveset's friction.
    slide: Unit = 0,
    facing: motion.Facing = .right,
    action: Action = .idle,
    /// The running move's index, or `no_move`.
    move: u8 = no_move,
    /// Frames into the current action (a move's frame, 1-based once it runs).
    frame: u16 = 0,
    /// Frames left in hitstun, blockstun, knockdown, landing or a throw hold.
    stun: u16 = 0,
    health: i32 = 0,
    meter: i32 = 0,
    /// Hits taken in the current combo.
    combo: u16 = 0,
    /// The running move's contact.
    contact: Contact = .none,
    /// The `first` frame of the running move's last hit-box group that
    /// connected: each group hits once, so multi-hit moves hit per group.
    hit_group: u16 = 0,
    /// Hit in the air: lands into a knockdown.
    juggled: bool = false,
    /// Who holds this fighter in a throw (the attacker's move), `no_move` otherwise.
    thrown_by: u8 = no_move,
    /// Wakeup throw-invulnerability frames (set when rising from knockdown).
    throw_invuln: u8 = 0,

    /// Whether the fighter is off the floor.
    pub fn airborne(self: State) bool {
        return self.y > 0 or self.action == .jump;
    }

    /// Whether the fighter may start something new this frame.
    pub fn actionable(self: State) bool {
        return switch (self.action) {
            .idle, .walk_forward, .walk_back, .crouch => true,
            else => false,
        };
    }
};

/// A fighter: its state and its input buffer.
pub const Fighter = struct {
    state: State = .{},
    input: motion.Buffer = .{},
};

/// The stage both stand on.
pub const Stage = struct {
    /// Walls at ±this.
    half_width: Unit = 45_000,
    /// The farthest the two may be apart (the camera's reach).
    max_distance: Unit = 35_000,
    /// Where each fighter starts, from the centre.
    start_distance: Unit = 12_000,
};

/// What one fighter's controls say this frame.
pub const Input = struct {
    stick: motion.Stick = .{},
    buttons: motion.Buttons = 0,
};

/// Something that happened this frame, for the game (sounds, shake, the HUD,
/// the event trace, and Lua `zigame.on`).
pub const Event = struct {
    pub const Kind = enum(u8) { hit, block, throw, tech, ko, whiff, round_start, round_end, match_end };
    kind: Kind,
    /// The fighter who did it (0 or 1).
    attacker: u1,
    move: u8,
    /// Damage dealt (after scaling), 0 for a block without chip.
    damage: i32 = 0,
    /// The hit-stop it caused — how hard it felt.
    hitstop: u8 = 0,
    /// True when the strike interrupted the opponent during attack startup/active.
    counter_hit: bool = false,
    /// Where the contact was (the middle of the overlap).
    x: Unit = 0,
    y: Unit = 0,
};

/// Maximum simultaneous deterministic integer projectiles in a match.
pub const max_projectiles: usize = 8;

/// The highest a fighter or a projectile goes, in units: 1,000 m, the most a
/// moves file may give any distance. A jump with `"gravity": 0` or a
/// projectile with an upward `vy` climbed until `y` overflowed `i32` (frame
/// ~215 at the 1,000 m a frame a file may give; pre-release review, 2026-12).
/// A fighter stops there and falls; a projectile above it is gone.
pub const ceiling: Unit = @intFromFloat(frame_data.max_units);

/// One live integer-simulated fighting projectile (fireball, energy wave, etc.).
pub const Projectile = struct {
    active: bool = false,
    owner: u1 = 0,
    move: u8 = no_move,
    x: Unit = 0,
    y: Unit = 0,
    vx: Unit = 0,
    vy: Unit = 0,
    width: Unit = 0,
    height: Unit = 0,
    remaining: u16 = 0,
    hits_left: u8 = 0,
    cooldown: u8 = 0,
};

/// Events a frame can make: contacts, projectile hits, throws/techs, KOs.
pub const max_events: usize = 12;

/// Frames a press waits in the buffer for the fighter to be able to act.
pub const buffer_leniency: usize = 4;

/// **Two fighters on a stage.** A plain value; copy it to save it.
pub const Match = struct {
    fighters: [2]Fighter = .{ .{}, .{} },
    stage: Stage = .{},
    /// Active deterministic projectiles (fireballs, etc.).
    projectiles: [max_projectiles]Projectile = @splat(.{}),
    /// Frames both fighters stay frozen (hit-stop).
    hitstop: u8 = 0,
    /// The length of the hit-stop that just ended: presses made during it
    /// stay in the buffer that much longer, so a cancel typed in the freeze
    /// comes out on the first frame after it.
    thawed: u8 = 0,
    /// Frames stepped since the start.
    frame: u32 = 0,
    events: [max_events]Event = undefined,
    event_count: u8 = 0,

    /// A fresh round: both at their start marks, full health, facing in.
    pub fn start(sets: [2]*const Moveset, stage: Stage) Match {
        var result: Match = .{ .stage = stage };
        for (&result.fighters, sets, 0..) |*fighter, set, index| {
            fighter.state = .{
                .x = if (index == 0) -@divTrunc(stage.start_distance, 2) else @divTrunc(stage.start_distance, 2),
                .facing = if (index == 0) .right else .left,
                .health = set.health,
            };
        }
        return result;
    }

    /// This frame's events.
    pub fn frameEvents(self: *const Match) []const Event {
        return self.events[0..self.event_count];
    }

    fn emit(self: *Match, event: Event) void {
        if (self.event_count == max_events) return;
        self.events[self.event_count] = event;
        self.event_count += 1;
    }

    /// **Step one frame.**
    pub fn step(self: *Match, sets: [2]*const Moveset, inputs: [2]Input) void {
        self.frame +%= 1;
        self.event_count = 0;
        for (&self.fighters, inputs) |*fighter, input| {
            fighter.input.push(motion.direction(input.stick, fighter.state.facing), input.buttons);
        }
        if (self.hitstop > 0) {
            self.hitstop -= 1;
            return;
        }
        const leniency = buffer_leniency + self.thawed;
        self.thawed = 0;
        for (&self.fighters, sets) |*fighter, set| decide(fighter, set, leniency);
        for (&self.fighters, sets) |*fighter, set| advance(&fighter.state, set);
        self.spawnProjectiles(sets);
        self.resolve(sets);
        self.stepProjectiles(sets);
        self.separate(sets);
        self.landThrows(sets);
        for (&self.fighters, sets) |*fighter, set| settle(&fighter.state, set);
        self.faceEachOther();
        for (&self.fighters, 0..) |*fighter, index| {
            if (fighter.state.health <= 0 and fighter.state.action != .ko) {
                fighter.state.health = 0;
                fighter.state.action = .ko;
                fighter.state.move = no_move;
                fighter.state.frame = 0;
                self.emit(.{ .kind = .ko, .attacker = @intCast(1 - index), .move = no_move });
            }
        }
    }

    /// Resolve every hit box and throw box against the other fighter,
    /// both sides from the same frame's boxes, then apply both.
    fn resolve(self: *Match, sets: [2]*const Moveset) void {
        var contacts: [2]?Found = .{ null, null };
        for (0..2) |index| {
            contacts[index] = findContact(&self.fighters[index].state, sets[index], &self.fighters[1 - index], sets[1 - index]);
        }
        // Two throws on the same frame break each other.
        if (contacts[0] != null and contacts[1] != null and contacts[0].?.throw and contacts[1].?.throw) {
            for (0..2) |index| self.tech(@intCast(index), sets);
            return;
        }
        var stop: u8 = 0;
        for (0..2) |index| {
            const contact = contacts[index] orelse continue;
            stop = @max(stop, self.apply(@intCast(index), contact, sets));
        }
        self.hitstop = @max(self.hitstop, stop);
        self.thawed = @max(self.thawed, stop);
        // A held fighter breaks the throw by throwing inside the window.
        for (0..2) |index| {
            const held = &self.fighters[index];
            if (held.state.action != .thrown) continue;
            if (throwCommand(held, sets[index])) |back| {
                held.input.consume(back);
                self.tech(@intCast(1 - index), sets);
            }
        }
    }

    /// Apply attacker `index`'s contact on the other; returns the hit-stop.
    fn apply(self: *Match, index: u1, contact: Found, sets: [2]*const Moveset) u8 {
        const attacker = &self.fighters[index].state;
        const defender = &self.fighters[1 - index].state;
        const set = sets[index];
        const move = set.moves[contact.move];
        attacker.hit_group = contact.group;
        if (contact.throw) {
            attacker.contact = .hit;
            defender.action = .thrown;
            defender.move = no_move;
            defender.frame = 0;
            defender.stun = move.tech_window;
            defender.thrown_by = contact.move;
            defender.vx = 0;
            defender.vy = 0;
            defender.slide = 0;
            self.emit(.{ .kind = .throw, .attacker = index, .move = contact.move, .x = contact.x, .y = contact.y });
            return 0;
        }
        const away: Unit = if (defender.x >= attacker.x) 1 else -1;
        return self.applyStrike(index, contact.move, move.hit, contact.blocked, contact.counter_hit, away, contact.x, contact.y, sets, true);
    }

    /// Shared strike resolution for both melee attacks and projectiles.
    fn applyStrike(
        self: *Match,
        index: u1,
        move_index: u8,
        hit: frame_data.Hit,
        blocked: bool,
        counter_hit: bool,
        away: Unit,
        hit_x: Unit,
        hit_y: Unit,
        sets: [2]*const Moveset,
        update_attacker_contact: bool,
    ) u8 {
        const attacker = &self.fighters[index].state;
        const defender = &self.fighters[1 - index].state;
        const set = sets[index];
        if (blocked) {
            if (update_attacker_contact) attacker.contact = .block;
            defender.action = .blockstun;
            defender.move = no_move;
            defender.frame = 0;
            defender.stun = hit.blockstun;
            defender.health -= hit.chip;
            attacker.meter = @min(set.meter_max, attacker.meter + hit.meter_gain / 2);
            self.push(index, hit.pushback * away);
            self.emit(.{ .kind = .block, .attacker = index, .move = move_index, .damage = hit.chip, .hitstop = hit.hitstop, .x = hit_x, .y = hit_y });
            return hit.hitstop;
        }
        if (update_attacker_contact) attacker.contact = .hit;
        const defender_set = sets[1 - index];
        defender.combo += 1;
        var base_damage: u32 = @as(u32, hit.damage) * defender_set.scaling.percent(defender.combo) / 100;
        if (counter_hit) base_damage = base_damage * 110 / 100;
        const damage: i32 = @intCast(base_damage);
        const hitstun: u16 = if (counter_hit) hit.hitstun +| 3 else hit.hitstun;
        const hitstop: u8 = if (counter_hit) hit.hitstop +| 2 else hit.hitstop;
        defender.health -= damage;
        attacker.meter = @min(set.meter_max, attacker.meter + hit.meter_gain);
        defender.move = no_move;
        defender.frame = 0;
        const was_airborne = defender.airborne();
        if (hit.launch > 0 or was_airborne) {
            defender.action = .hitstun;
            defender.vy = @max(hit.launch, if (was_airborne) @divTrunc(defender_set.jump_velocity, 3) else 0);
            defender.vx = 0;
            defender.juggled = true;
            defender.stun = hitstun;
            if (defender.y == 0) defender.y = 1;
        } else if (hit.knockdown) {
            defender.action = .knockdown;
            defender.stun = defender_set.knockdown_frames;
        } else {
            defender.action = .hitstun;
            defender.stun = hitstun;
        }
        self.push(index, hit.pushback * away);
        self.emit(.{ .kind = .hit, .attacker = index, .move = move_index, .damage = damage, .hitstop = hitstop, .counter_hit = counter_hit, .x = hit_x, .y = hit_y });
        return hitstop;
    }

    /// Spawn projectiles whose move reached `projectile.spawn_frame` this tick.
    fn spawnProjectiles(self: *Match, sets: [2]*const Moveset) void {
        for (0..2) |index| {
            const state = self.fighters[index].state;
            if (state.action != .attack or state.move == no_move) continue;
            const move = sets[index].moves[state.move];
            const spec = move.projectile;
            if (spec.spawn_frame == 0 or state.frame != spec.spawn_frame) continue;
            const owner: u1 = @intCast(index);
            var owned_active: u8 = 0;
            for (self.projectiles) |proj| {
                if (proj.active and proj.owner == owner) owned_active += 1;
            }
            if (owned_active >= spec.max_active) continue;
            for (&self.projectiles) |*slot| {
                if (slot.active) continue;
                const sign = facingSign(state.facing);
                slot.* = .{
                    .active = true,
                    .owner = owner,
                    .move = state.move,
                    .x = state.x + spec.offset_x * sign,
                    .y = state.y + spec.offset_y,
                    .vx = spec.speed * sign,
                    .vy = spec.vy,
                    .width = spec.width,
                    .height = spec.height,
                    .remaining = spec.lifetime,
                    .hits_left = @max(spec.hits, 1),
                    .cooldown = 0,
                };
                break;
            }
        }
    }

    /// Advance active projectiles, resolve fireball clashes, and hit/block defenders.
    fn stepProjectiles(self: *Match, sets: [2]*const Moveset) void {
        const limit = self.stage.half_width + 20_000;
        for (&self.projectiles) |*proj| {
            if (!proj.active) continue;
            proj.x += proj.vx;
            proj.y += proj.vy;
            if (proj.cooldown > 0) proj.cooldown -= 1;
            if (proj.remaining <= 1 or proj.x < -limit or proj.x > limit or proj.y < -10_000 or proj.y > ceiling) {
                proj.active = false;
                continue;
            }
            proj.remaining -= 1;
        }
        // Projectile-vs-projectile clash (opposing fireballs cancel hits).
        for (0..max_projectiles) |first| {
            if (!self.projectiles[first].active) continue;
            for (first + 1..max_projectiles) |second| {
                if (!self.projectiles[second].active) continue;
                if (self.projectiles[first].owner == self.projectiles[second].owner) continue;
                const box_a = projectileBox(self.projectiles[first]);
                const box_b = projectileBox(self.projectiles[second]);
                if (overlapX(box_a, box_b) == null or !overlapY(box_a, box_b)) continue;
                self.projectiles[first].hits_left -|= 1;
                self.projectiles[second].hits_left -|= 1;
                if (self.projectiles[first].hits_left == 0) self.projectiles[first].active = false;
                if (self.projectiles[second].hits_left == 0) self.projectiles[second].active = false;
                if (!self.projectiles[first].active) break;
            }
        }
        // Projectile-vs-opponent contact.
        var stop: u8 = 0;
        for (&self.projectiles) |*proj| {
            if (!proj.active or proj.cooldown > 0 or proj.hits_left == 0) continue;
            const owner_set = sets[proj.owner];
            if (proj.move == no_move or proj.move >= owner_set.moves.len) {
                proj.active = false;
                continue;
            }
            const defender_index: usize = 1 - @as(usize, proj.owner);
            const defender_fighter = &self.fighters[defender_index];
            const defender = &defender_fighter.state;
            if (defender.action == .ko or defender.action == .knockdown or defender.action == .thrown) continue;
            var hurt_buffer: [16]Box = undefined;
            const hurt = hurtBoxes(defender.*, sets[defender_index], &hurt_buffer);
            const pbox = projectileBox(proj.*);
            var hit_point: ?[2]Unit = null;
            for (hurt) |hurt_box| {
                const world_hurt = worldBox(defender.*, hurt_box);
                if (overlapX(pbox, world_hurt) == null or !overlapY(pbox, world_hurt)) continue;
                hit_point = .{
                    @divTrunc(@max(pbox.left, world_hurt.left) + @min(pbox.right, world_hurt.right), 2),
                    @divTrunc(@max(pbox.bottom, world_hurt.bottom) + @min(pbox.top, world_hurt.top), 2),
                };
                break;
            }
            const point = hit_point orelse continue;
            const hit = owner_set.moves[proj.move].projectile.hit;
            const blocked = blocks(defender_fighter, hit.guard);
            const counter_hit = !blocked and isCounterWindow(defender.*, sets[defender_index]);
            const away: Unit = if (proj.vx > 0) 1 else if (proj.vx < 0) -1 else if (defender.x >= proj.x) 1 else -1;
            stop = @max(stop, self.applyStrike(proj.owner, proj.move, hit, blocked, counter_hit, away, point[0], point[1], sets, false));
            proj.hits_left -|= 1;
            if (proj.hits_left == 0) proj.active = false else proj.cooldown = 6;
        }
        self.hitstop = @max(self.hitstop, stop);
        self.thawed = @max(self.thawed, stop);
    }

    /// Pushback: the defender slides away, unless it is at the wall — then
    /// the attacker slides back instead.
    fn push(self: *Match, attacker_index: u1, speed: Unit) void {
        const defender = &self.fighters[1 - attacker_index].state;
        const attacker = &self.fighters[attacker_index].state;
        const wall = self.stage.half_width;
        const cornered = (speed > 0 and defender.x >= wall) or (speed < 0 and defender.x <= -wall);
        if (cornered) attacker.slide = -speed else defender.slide = speed;
    }

    /// A throw whose tech window ran out lands: the thrower's move deals its
    /// damage and the held fighter goes down.
    fn landThrows(self: *Match, sets: [2]*const Moveset) void {
        for (0..2) |index| {
            const held = &self.fighters[index].state;
            if (held.action != .thrown or held.stun > 0) continue;
            const throw_move = held.thrown_by;
            const thrower_set = sets[1 - index];
            const move = thrower_set.moves[throw_move];
            held.health -= move.hit.damage;
            held.action = .knockdown;
            held.stun = sets[index].knockdown_frames;
            held.frame = 0;
            held.thrown_by = no_move;
            const away: Unit = if (held.x >= self.fighters[1 - index].state.x) 1 else -1;
            held.slide = away * move.hit.pushback;
            self.emit(.{ .kind = .hit, .attacker = @intCast(1 - index), .move = throw_move, .damage = move.hit.damage, .hitstop = move.hit.hitstop, .x = held.x, .y = held.y });
            self.hitstop = @max(self.hitstop, move.hit.hitstop);
            self.thawed = @max(self.thawed, move.hit.hitstop);
        }
    }

    /// A broken throw: both let go and step apart.
    fn tech(self: *Match, attacker_index: u1, sets: [2]*const Moveset) void {
        for (&self.fighters, sets, 0..) |*fighter, set, index| {
            const state = &fighter.state;
            state.action = .blockstun;
            state.move = no_move;
            state.frame = 0;
            state.stun = 12;
            state.thrown_by = no_move;
            const away: Unit = if (state.x >= self.fighters[1 - index].state.x) 1 else -1;
            state.slide = away * @divTrunc(set.walk_forward * 3, 2);
        }
        self.emit(.{ .kind = .tech, .attacker = attacker_index, .move = no_move });
    }

    /// Push boxes keep the two apart; the walls and the camera's reach hold them in.
    fn separate(self: *Match, sets: [2]*const Moveset) void {
        const wall = self.stage.half_width;
        for (&self.fighters) |*fighter| fighter.state.x = std.math.clamp(fighter.state.x, -wall, wall);
        const first = &self.fighters[0].state;
        const second = &self.fighters[1].state;
        const first_push = worldBox(first.*, pushBox(first.*, sets[0]));
        const second_push = worldBox(second.*, pushBox(second.*, sets[1]));
        if (overlapX(first_push, second_push)) |overlap| {
            if (overlapY(first_push, second_push)) {
                // Push the one on the left left and the one on the right right.
                const first_left = first.x < second.x or (first.x == second.x and first.facing == .right);
                const sign: Unit = if (first_left) -1 else 1;
                var first_share = @divTrunc(overlap, 2);
                var second_share = overlap - first_share;
                // Against a wall the other one takes all of it.
                if (sign < 0 and first.x - first_share < -wall) {
                    first_share = first.x + wall;
                    second_share = overlap - first_share;
                } else if (sign > 0 and first.x + first_share > wall) {
                    first_share = wall - first.x;
                    second_share = overlap - first_share;
                }
                if (-sign < 0 and second.x - second_share < -wall) {
                    second_share = second.x + wall;
                    first_share = overlap - second_share;
                } else if (-sign > 0 and second.x + second_share > wall) {
                    second_share = wall - second.x;
                    first_share = overlap - second_share;
                }
                first.x += sign * first_share;
                second.x -= sign * second_share;
            }
        }
        // The camera's reach: the one walking away is held back.
        const gap = second.x - first.x;
        const reach = self.stage.max_distance;
        if (gap > reach or gap < -reach) {
            const excess = (if (gap > 0) gap else -gap) - reach;
            const toward_second: Unit = if (gap > 0) 1 else -1;
            const first_away = (first.vx + first.slide) * toward_second < 0;
            const second_away = (second.vx + second.slide) * toward_second > 0;
            if (first_away and !second_away) {
                first.x += toward_second * excess;
            } else if (second_away and !first_away) {
                second.x -= toward_second * excess;
            } else {
                const half = @divTrunc(excess, 2);
                first.x += toward_second * half;
                second.x -= toward_second * (excess - half);
            }
        }
        for (&self.fighters) |*fighter| fighter.state.x = std.math.clamp(fighter.state.x, -wall, wall);
    }

    fn faceEachOther(self: *Match) void {
        const first = &self.fighters[0].state;
        const second = &self.fighters[1].state;
        if (first.x == second.x) return;
        for (&self.fighters, 0..) |*fighter, index| {
            const state = &fighter.state;
            if (!state.actionable() or state.airborne()) continue;
            const other = self.fighters[1 - index].state;
            state.facing = if (other.x > state.x) .right else .left;
        }
    }

    /// A hash of everything that decides the next frame.
    pub fn digest(self: *const Match) u64 {
        var hasher: std.hash.Wyhash = .init(0xF16_47);
        hashValue(&hasher, self.frame);
        hashValue(&hasher, self.hitstop);
        hashValue(&hasher, self.thawed);
        for (self.fighters) |fighter| {
            inline for (@typeInfo(State).@"struct".field_names) |name| hashValue(&hasher, @field(fighter.state, name));
            for (0..motion.capacity) |back| {
                const frame = fighter.input.at(back);
                hashValue(&hasher, frame.direction);
                hashValue(&hasher, frame.held);
            }
            hashValue(&hasher, fighter.input.count);
            hashValue(&hasher, fighter.input.consumed);
        }
        for (self.projectiles) |proj| {
            hashValue(&hasher, proj.active);
            if (!proj.active) continue;
            inline for (@typeInfo(Projectile).@"struct".field_names) |name| {
                if (!comptime std.mem.eql(u8, name, "active")) hashValue(&hasher, @field(proj, name));
            }
        }
        return hasher.final();
    }
};

fn hashValue(hasher: *std.hash.Wyhash, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"enum" => hashValue(hasher, @backingInt(value)),
        .bool => hashValue(hasher, @as(u8, @intFromBool(value))),
        .int => {
            // Eight bytes whatever the width, so every target hashes alike.
            const wide: i64 = value;
            hasher.update(std.mem.asBytes(&wide));
        },
        else => @compileError("cannot hash " ++ @typeName(T)),
    }
}

/// A found contact: where, whether blocked, whether a throw.
const Found = struct {
    /// The attacker's move that connected (read before either side is
    /// applied: in a trade the first application ends the other's move).
    move: u8,
    throw: bool,
    blocked: bool,
    counter_hit: bool = false,
    group: u16,
    x: Unit,
    y: Unit,
};

/// **Decide**: start a move (or cancel into one), else walk, crouch or jump.
fn decide(fighter: *Fighter, set: *const Moveset, leniency: usize) void {
    const state = &fighter.state;
    const newest = fighter.input.at(0).direction;
    const can_cancel = state.action == .attack and state.move != no_move;
    if (state.actionable() or can_cancel or (state.action == .jump and state.move == no_move)) {
        if (chooseMove(fighter, set, leniency)) |chosen| {
            startMove(state, set, chosen.index);
            fighter.input.consume(chosen.back);
            return;
        }
    }
    if (!state.actionable()) return;
    switch (newest) {
        7, 8, 9 => {
            state.action = .jump;
            state.frame = 0;
            state.vy = set.jump_velocity;
            const forward: Unit = switch (newest) {
                7 => -set.jump_forward,
                9 => set.jump_forward,
                else => 0,
            };
            state.vx = forward * facingSign(state.facing);
        },
        1, 2, 3 => setGround(state, .crouch, 0),
        6 => setGround(state, .walk_forward, set.walk_forward * facingSign(state.facing)),
        4 => setGround(state, .walk_back, -set.walk_back * facingSign(state.facing)),
        else => setGround(state, .idle, 0),
    }
}

fn setGround(state: *State, action: Action, vx: Unit) void {
    if (state.action != action) state.frame = 0;
    state.action = action;
    state.vx = vx;
}

const Chosen = struct { index: u8, back: usize };

/// The first move, in the moveset's command order, that the buffer asks for
/// and the fighter may start now.
fn chooseMove(fighter: *const Fighter, set: *const Moveset, leniency: usize) ?Chosen {
    const state = fighter.state;
    const airborne = state.airborne();
    for (set.order) |index| {
        const move = set.moves[index];
        if (airborne and !move.from.airborne) continue;
        if (!airborne and !move.from.standing and !move.from.crouching) continue;
        if (move.meter_cost > 0 and state.meter < move.meter_cost) continue;
        if (move.level == .throw and airborne) continue;
        if (state.action == .attack and !cancelAllows(state, set, index)) continue;
        const back = motion.find(&fighter.input, move.command, leniency) orelse continue;
        if (!airborne) {
            // Evaluate crouching stance on the frame the button was pressed so
            // buffered crouching normals (e.g. `2L` pressed during hit-stop or
            // recovery) are not dropped if down is released a frame early.
            const crouching = isDown(fighter.input.at(back).direction);
            if (crouching and !move.from.crouching) continue;
            if (!crouching and !move.from.standing) continue;
        }
        return .{ .index = index, .back = back };
    }
    return null;
}

fn isDown(dir: motion.Direction) bool {
    return dir == 1 or dir == 2 or dir == 3;
}

/// Whether the running move's cancel windows allow `into` now.
fn cancelAllows(state: State, set: *const Moveset, into: u8) bool {
    if (state.move == no_move) return false;
    const move = set.moves[state.move];
    for (move.cancels) |window| {
        if (state.frame < window.first or state.frame > window.last) continue;
        const allowed = switch (state.contact) {
            .hit => window.on.hit,
            .block => window.on.block,
            .none => window.on.whiff,
        };
        if (!allowed) continue;
        if (window.into & (@as(u64, 1) << @intCast(into)) != 0) return true;
    }
    return false;
}

fn startMove(state: *State, set: *const Moveset, index: u8) void {
    const move = set.moves[index];
    state.meter -= move.meter_cost;
    const airborne = state.airborne();
    state.action = .attack;
    state.move = index;
    state.frame = 0;
    state.contact = .none;
    state.hit_group = 0;
    if (!airborne) state.vx = 0;
}

/// **Advance** one frame: the move's frame and movement, gravity, landing, stun.
fn advance(state: *State, set: *const Moveset) void {
    const sign = facingSign(state.facing);
    if (state.throw_invuln > 0) state.throw_invuln -= 1;
    switch (state.action) {
        .attack => {
            state.frame += 1;
            const move = set.moves[state.move];
            var moved = false;
            for (move.movement) |velocity| {
                if (state.frame < velocity.first or state.frame > velocity.last) continue;
                state.vx = velocity.dx * sign;
                if (velocity.dy != 0) state.vy = velocity.dy;
                moved = true;
            }
            if (!moved and !state.airborne()) state.vx = 0;
        },
        .hitstun, .blockstun, .knockdown, .landing, .thrown => {
            state.frame += 1;
            if (state.stun > 0 and !(state.action == .hitstun and state.juggled and state.y > 0)) state.stun -= 1;
        },
        else => state.frame +|= 1,
    }
    state.x += state.vx + state.slide;
    if (state.slide > 0) state.slide = @max(0, state.slide - set.friction) else if (state.slide < 0) state.slide = @min(0, state.slide + set.friction);
    if (state.y > 0 or state.vy > 0) {
        state.y += state.vy;
        state.vy -= set.gravity;
        if (state.y > ceiling) {
            state.y = ceiling;
            state.vy = @min(state.vy, 0);
        }
        if (state.y <= 0) land(state, set);
    }
}

fn land(state: *State, set: *const Moveset) void {
    state.y = 0;
    state.vy = 0;
    state.vx = 0;
    if (state.juggled) {
        state.juggled = false;
        state.action = .knockdown;
        state.stun = set.knockdown_frames;
        state.frame = 0;
        state.move = no_move;
        return;
    }
    switch (state.action) {
        .jump, .attack => {
            state.move = no_move;
            state.action = if (set.landing_frames > 0) .landing else .idle;
            state.stun = set.landing_frames;
            state.frame = 0;
        },
        else => {},
    }
}

/// **Settle**: a finished move or an expired stun returns to neutral.
fn settle(state: *State, set: *const Moveset) void {
    switch (state.action) {
        .attack => {
            const move = set.moves[state.move];
            if (state.frame >= move.total and !state.airborne()) toNeutral(state);
            if (state.frame >= move.total and state.airborne()) {
                state.action = .jump;
                state.move = no_move;
            }
        },
        .hitstun, .blockstun, .knockdown, .landing => {
            if (state.stun == 0 and !state.airborne()) {
                const rising = state.action == .knockdown;
                toNeutral(state);
                state.combo = 0;
                if (rising) state.throw_invuln = 5;
            }
        },
        else => {},
    }
}

fn toNeutral(state: *State) void {
    state.action = .idle;
    state.move = no_move;
    state.frame = 0;
    state.contact = .none;
    state.vx = 0;
}

/// The command that breaks a throw: any of the held fighter's throws.
fn throwCommand(fighter: *const Fighter, set: *const Moveset) ?usize {
    for (set.order) |index| {
        const move = set.moves[index];
        if (move.level != .throw) continue;
        if (motion.find(&fighter.input, move.command, 0)) |back| return back;
    }
    return null;
}

/// Find the attacker's contact on the defender this frame, if any.
fn findContact(attacker: *const State, set: *const Moveset, defender_fighter: *const Fighter, defender_set: *const Moveset) ?Found {
    if (attacker.action != .attack or attacker.move == no_move) return null;
    const defender = &defender_fighter.state;
    if (defender.action == .ko or defender.action == .knockdown or defender.action == .thrown) return null;
    const move = set.moves[attacker.move];
    var hurt_buffer: [16]Box = undefined;
    const hurt = hurtBoxes(defender.*, defender_set, &hurt_buffer);
    for (move.boxes) |timed| {
        if (!boxOut(attacker.*, timed)) continue;
        if (timed.first <= attacker.hit_group) continue; // this group already connected
        const throw = timed.kind == .throw;
        if (throw) {
            // A throw grabs a grounded fighter who is not reeling or wakeup-throw-invulnerable.
            if (defender.airborne() or defender.action == .hitstun or defender.action == .blockstun or defender.throw_invuln > 0) continue;
        }
        const hit_box = worldBox(attacker.*, timed.box);
        for (hurt) |hurt_box| {
            const world_hurt = worldBox(defender.*, hurt_box);
            if (overlapX(hit_box, world_hurt) == null or !overlapY(hit_box, world_hurt)) continue;
            const middle_x = @divTrunc(@max(hit_box.left, world_hurt.left) + @min(hit_box.right, world_hurt.right), 2);
            const middle_y = @divTrunc(@max(hit_box.bottom, world_hurt.bottom) + @min(hit_box.top, world_hurt.top), 2);
            const blocked = !throw and blocks(defender_fighter, move.hit.guard);
            return .{
                .move = attacker.move,
                .throw = throw,
                .blocked = blocked,
                .counter_hit = !throw and !blocked and isCounterWindow(defender.*, defender_set),
                .group = timed.first,
                .x = middle_x,
                .y = middle_y,
            };
        }
    }
    return null;
}

/// True when `defender` is in the startup or active frames of an attack
/// (hitting them here scores a counter-hit with bonus hitstun & damage).
fn isCounterWindow(defender: State, defender_set: *const Moveset) bool {
    if (defender.action != .attack or defender.move == no_move or defender.move >= defender_set.moves.len) return false;
    const move = defender_set.moves[defender.move];
    const start = move.startup();
    if (start == 0) return defender.frame <= move.total;
    const end_active = start +| move.active() -| 1;
    return defender.frame >= 1 and defender.frame <= end_active;
}

/// A projectile's world-space hit box (centred horizontally on `x`, bottom at `y`).
pub fn projectileBox(proj: Projectile) WorldBox {
    const half_w = @divTrunc(proj.width, 2);
    return .{
        .left = proj.x - half_w,
        .right = proj.x + (proj.width - half_w),
        .bottom = proj.y,
        .top = proj.y + proj.height,
    };
}

/// Whether `timed` — a hit or throw box — is out on the fighter's current frame.
fn boxOut(state: State, timed: frame_data.TimedBox) bool {
    if (timed.kind != .hit and timed.kind != .throw) return false;
    if (state.action != .attack) return false;
    return state.frame >= timed.first and state.frame <= timed.last;
}

/// Whether the fighter shows a hit or throw box this frame (the overlay and
/// the frame-data measurement read the same rule the hits use).
pub fn attacking(state: State, set: *const Moveset) bool {
    if (state.action != .attack or state.move == no_move) return false;
    for (set.moves[state.move].boxes) |timed| {
        if (boxOut(state, timed)) return true;
    }
    return false;
}

/// Whether the defender blocks a hit of `guard`: holding back on the ground
/// while able to act (or already blocking); a high must be blocked
/// standing, a low crouching.
fn blocks(defender_fighter: *const Fighter, guard: frame_data.Guard) bool {
    const defender = defender_fighter.state;
    if (guard == .unblockable) return false;
    if (defender.airborne()) return false;
    if (!(defender.actionable() or defender.action == .blockstun)) return false;
    const dir = defender_fighter.input.at(0).direction;
    const standing_block = dir == 4;
    const crouching_block = dir == 1;
    return switch (guard) {
        .mid => standing_block or crouching_block,
        .high => standing_block,
        .low => crouching_block,
        .unblockable => false,
    };
}

/// A box in world space.
pub const WorldBox = struct {
    left: Unit,
    right: Unit,
    bottom: Unit,
    top: Unit,
};

/// `box` (in the fighter's space) placed in the world: mirrored when it faces left.
pub fn worldBox(state: State, box: Box) WorldBox {
    const bottom = state.y + box.y;
    return switch (state.facing) {
        .right => .{ .left = state.x + box.x, .right = state.x + box.x + box.width, .bottom = bottom, .top = bottom + box.height },
        .left => .{ .left = state.x - box.x - box.width, .right = state.x - box.x, .bottom = bottom, .top = bottom + box.height },
    };
}

/// The horizontal overlap of two boxes (> 0), or null.
pub fn overlapX(first: WorldBox, second: WorldBox) ?Unit {
    const overlap = @min(first.right, second.right) - @max(first.left, second.left);
    return if (overlap > 0) overlap else null;
}

/// Whether two boxes overlap vertically.
pub fn overlapY(first: WorldBox, second: WorldBox) bool {
    return @min(first.top, second.top) - @max(first.bottom, second.bottom) > 0;
}

/// The hurt boxes the fighter shows now: the running move's for this frame
/// if it lists any, else the stance's. Knocked down or KO: none.
pub fn hurtBoxes(state: State, set: *const Moveset, out: []Box) []const Box {
    if (state.action == .knockdown or state.action == .ko) return out[0..0];
    var count: usize = 0;
    if (state.action == .attack and state.move != no_move) {
        if (set.moves[state.move].invincibleOn(state.frame)) return out[0..0];
        for (set.moves[state.move].boxes) |timed| {
            if (timed.kind != .hurt or state.frame < timed.first or state.frame > timed.last) continue;
            if (count == out.len) break;
            out[count] = timed.box;
            count += 1;
        }
        if (count > 0) return out[0..count];
    }
    const stance = stanceOf(state, set);
    const listed = stance.hurt[0..@min(stance.hurt.len, out.len)];
    @memcpy(out[0..listed.len], listed);
    return out[0..listed.len];
}

/// The hit and throw boxes out on the fighter's current frame (every one,
/// connected or not: the overlay shows what the move puts out).
pub fn attackBoxes(state: State, set: *const Moveset, out: []frame_data.TimedBox) []const frame_data.TimedBox {
    if (state.action != .attack or state.move == no_move) return out[0..0];
    var count: usize = 0;
    for (set.moves[state.move].boxes) |timed| {
        if (!boxOut(state, timed)) continue;
        if (count == out.len) break;
        out[count] = timed;
        count += 1;
    }
    return out[0..count];
}

/// The push box the fighter shows now.
pub fn pushBox(state: State, set: *const Moveset) Box {
    if (state.action == .attack and state.move != no_move) {
        for (set.moves[state.move].boxes) |timed| {
            if (timed.kind == .push and state.frame >= timed.first and state.frame <= timed.last) return timed.box;
        }
    }
    return stanceOf(state, set).push;
}

fn stanceOf(state: State, set: *const Moveset) frame_data.StanceBoxes {
    if (state.airborne()) return set.airborne;
    if (state.action == .crouch) return set.crouching;
    if (state.action == .attack and state.move != no_move and set.moves[state.move].from.crouching and !set.moves[state.move].from.standing) return set.crouching;
    return set.standing;
}

fn facingSign(facing: motion.Facing) Unit {
    return if (facing == .right) 1 else -1;
}

test {
    _ = @import("match_tests.zig");
}
