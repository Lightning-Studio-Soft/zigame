//! **Ragdoll**: a skinned character that can go limp and get up again
//! (docs/PHYSICS.md → "A character that falls").
//!
//! Put it on the entity that draws the model. Its body is a file beside the
//! model (`assets/hero.glb.body.json`, "A body from a skeleton"), or one
//! fitted as the model loads when there is none. While it is `animated` the
//! parts follow the clips and touch nothing, but a ray hits them: a shot
//! names the bone. A push rocks the part it hits and fades back into the
//! clip; one harder than `knock_down` makes the whole body limp, with the
//! speed every bone had. Lying still it settles, and `get_up_after` seconds
//! later (or when told) it gets up where it lies: the clip is picked by the
//! side it lies on, and the pose it lay in fades into it.
//!
//! **State is data.** What it is doing, for how long, on which side it lies,
//! where its pelvis is and how its joints are bent are fields, left out of a
//! scene file at their defaults: a save and a late joiner find it lying where
//! it lay. While it falls only the joints that carry it are kept (`joints`),
//! which is all the network needs to send; at rest all of them are.
//!
//! **What it did is told as events**: `ragdoll_hit` (a push rocked it),
//! `ragdoll_fell`, `ragdoll_settled` and `ragdoll_up`, about what carries the
//! character (its capsule), with the entity that has the `Ragdoll` as the
//! other one.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const ActiveRagdoll = @import("active_ragdoll.zig").ActiveRagdoll;
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const character_body = @import("character_body.zig");
const event_bus = @import("event_bus.zig");
const mesh_renderer = @import("mesh_renderer.zig");
const nav_agent = @import("nav_agent.zig");
const reactions = @import("reactions.zig");
const rigid_body = @import("rigid_body.zig");
const vehicle = @import("vehicle.zig");

const Entity = world_mod.Entity;
const World = world_mod.World;

/// One field of the component, as the registry describes it.
pub const FieldDescriptor = component_meta.FieldDescriptor;
/// The joints table, as the registry describes it.
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Most parts one body has (`physics/skeleton_body.zig`).
pub const max_parts: usize = 32;
/// The longest path and clip name, one more than fits.
pub const path_capacity: usize = 128;
pub const clip_capacity: usize = 64;
pub const loose_capacity: usize = 160;

pub const State = enum(u8) {
    /// The clips play; the parts follow them.
    animated,
    /// The body falls and lies; the clips hold still.
    limp,
    /// From where it lies back to the clips.
    getting_up,
};

/// Which side it lies on.
pub const Side = enum(u8) { back, front, left, right };

/// The events' names (`custom` ones, for `zigame.on` and a reaction row).
pub const hit_event = "ragdoll_hit";
pub const fell_event = "ragdoll_fell";
pub const settled_event = "ragdoll_settled";
pub const up_event = "ragdoll_up";

/// What a film has a character do that can fall (docs/STORY.md → "Somebody who
/// falls").
pub const Held = enum(u8) {
    /// Nothing: it is the game's.
    free,
    /// It stands and plays its clips, whatever pushes it.
    up,
    /// What the film's keys of `state` say, and nothing of its own accord.
    out,
};

/// What the last event said it does.
pub const Told = enum(u8) { stands, falls, lies, rises };

/// One part's turn from the part above it, counted from the rest pose.
pub const JointTurn = struct {
    /// The part's place in the body, the pelvis being 0.
    part: u8 = 0,
    turn: math.Vec = .{ 0, 0, 0, 1 },
};

/// **Another machine moves this one** (a client of a state-sync match,
/// docs/NETWORKING.md → "Characters that fall"): what its `Ragdoll` says is
/// shown here and decided there. Set beside it by the network, never saved.
pub const Led = struct {
    /// Seconds this machine is ahead of what it is told: a player's own
    /// character.
    ahead: f32 = 0,
    /// The state last told.
    said: State = .animated,
    /// It stands here already, and the host still tells of its rise.
    risen: bool = false,
    /// Words heard of it, up to 2.
    words: u8 = 0,

    /// Whether it was in the state it is told before this machine heard of it.
    pub fn isFirst(self: *const Led) bool {
        return self.words < 2;
    }
};

/// Right before what the host says is written on `entity`'s `Ragdoll`.
pub fn listen(world: *World, entity: Entity) void {
    const ragdoll = world.getComponent(entity, Ragdoll) orelse return;
    const led = world.getComponentMut(entity, Led) orelse return;
    if (led.said == .getting_up and ragdoll.state == .animated) led.risen = true;
}

/// From now on it is another machine that says whether `entity` falls.
pub fn awaitWord(world: *World, entity: Entity) error{OutOfMemory}!void {
    try putLed(world, entity, .{});
}

/// Right after: `ahead` is how many seconds this machine is ahead of it.
pub fn heard(world: *World, entity: Entity, ahead: f32) error{OutOfMemory}!void {
    const ragdoll = world.getComponentMut(entity, Ragdoll) orelse return;
    var led = if (world.getComponent(entity, Led)) |kept| kept.* else Led{};
    led.words = @min(led.words + 1, 2);
    if (led.words == 1) {
        // What it did before is no news.
        ragdoll.told = .stands;
        ragdoll.told_pushes = null;
    }
    led.ahead = ahead;
    led.said = ragdoll.state;
    if (ragdoll.state != .getting_up) led.risen = false;
    if (led.risen) ragdoll.clearState();
    try putLed(world, entity, led);
}

/// The match is over: each one falls, lies and gets up by this game's own word
/// again, from what it was doing.
pub fn leaveAll(world: *World) void {
    while (true) {
        const led = world.entitiesWith(Led);
        if (led.len == 0) return;
        world.removeComponent(led[led.len - 1], Led);
    }
}

fn putLed(world: *World, entity: Entity, led: Led) error{OutOfMemory}!void {
    world.setComponent(entity, Led, led) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // It is gone.
        else => {},
    };
}

/// Whether another machine says what the `Ragdoll` of `entity` does.
pub fn isLed(world: *const World, entity: Entity) bool {
    return world.getComponent(entity, Led) != null;
}

/// What `Ragdoll.loose` says, one bone after another: `LeftUpperArm, Tail 0.5`.
pub const LooseNames = struct {
    parts: std.mem.SplitIterator(u8, .scalar),

    pub const Named = struct {
        /// All of it, for a bone that is itself called `Tail 1`.
        text: []const u8,
        bone: []const u8,
        /// How loose, 0 to 1.
        share: f32 = 1,
    };

    pub fn init(text: []const u8) LooseNames {
        return .{ .parts = std.mem.splitScalar(u8, text, ',') };
    }

    pub fn next(self: *LooseNames) ?Named {
        while (self.parts.next()) |part| {
            const text = std.mem.trim(u8, part, " \t\r\n");
            if (text.len == 0) continue;
            const plain = Named{ .text = text, .bone = text };
            const space = std.mem.lastIndexOfScalar(u8, text, ' ') orelse return plain;
            const share = std.fmt.parseFloat(f32, text[space + 1 ..]) catch return plain;
            return .{ .text = text, .bone = std.mem.trim(u8, text[0..space], " \t"), .share = if (share > 0) @min(share, 1) else 0 };
        }
        return null;
    }
};

pub const Ragdoll = struct {
    /// The body's file. Empty: the one beside the model, else one fitted.
    body: [path_capacity]u8 = @splat(0),
    body_len: u8 = 0,
    state: State = .animated,
    /// The push that knocks it over, as the speed it gives the whole body.
    knock_down: f32 = 2,
    /// Seconds it lies still before it gets up by itself; 0: when told.
    get_up_after: f32 = 0,
    from_back: [clip_capacity]u8 = @splat(0),
    from_back_len: u8 = 0,
    from_front: [clip_capacity]u8 = @splat(0),
    from_front_len: u8 = 0,
    from_left: [clip_capacity]u8 = @splat(0),
    from_left_len: u8 = 0,
    from_right: [clip_capacity]u8 = @splat(0),
    from_right_len: u8 = 0,
    /// Seconds from the pose it lies in to the clip's, and from the clip's end
    /// to what plays after.
    blend: f32 = 0.4,
    /// Seconds a pushed part takes back into the clip.
    recover: f32 = 0.6,
    /// How far a push rocks it, beside what it weighs.
    rock: f32 = 1,
    /// The bones that hang from it while its clips play (`LooseNames`).
    loose: [loose_capacity]u8 = @splat(0),
    loose_len: u8 = 0,
    /// How much of a part's own weight its limp joint still holds.
    stiffness: f32 = 0.1,
    /// Rays and overlaps meet the parts while it is animated.
    hit_shapes: bool = true,
    /// What the whole body weighs, kg; 0: what its file says.
    mass: f32 = 0,
    /// The collision layer it falls on. Empty: its capsule's or collider's.
    layer: [32]u8 = @splat(0),
    layer_len: u8 = 0,

    // ─── State, kept by the engine ──────────────────────────────────────────

    /// Seconds in `state`; once it lies still, the seconds until it did.
    time: f32 = 0,
    side: Side = .back,
    /// Limp and at rest: nothing moves it but a push.
    settled: bool = false,
    /// The pelvis in the world, while it is not `animated`.
    position: math.Vec = .{ 0, 0, 0, 0 },
    rotation: math.Vec = .{ 0, 0, 0, 1 },
    joints: [max_parts]JointTurn = @splat(.{}),
    joint_count: u8 = 0,
    /// How often the game has put it elsewhere while it lay or got up (a respawn),
    /// counted round: another machine then shows it there at once, whole.
    puts: u8 = 0,
    /// The last push that only rocked it: how many there were, which part, and
    /// how hard (kg m/s, in the world). What another machine needs to show it.
    pushes: u8 = 0,
    pushed_part: u8 = 0,
    push: math.Vec = .{ 0, 0, 0, 0 },
    /// Never saved: what the events last told, so each is told once.
    told: Told = .stands,
    /// The pushes told so far; null before the first look at it, which finds
    /// the ones of a save.
    told_pushes: ?u8 = null,
    /// Never saved: what a film has it do, asked again in every step, and the
    /// steps that is good for.
    held: Held = .free,
    held_steps: u8 = 0,

    /// The body file's path as written; empty for the model's own.
    pub fn getBody(self: *const Ragdoll) []const u8 {
        return self.body[0..self.body_len];
    }

    /// Set the body file's path (truncated at 127 bytes).
    pub fn setBody(self: *Ragdoll, text: []const u8) void {
        self.body_len = store(&self.body, text);
    }

    /// The clip that gets up from `side`; empty for none.
    pub fn getClip(self: *const Ragdoll, side: Side) []const u8 {
        return switch (side) {
            .back => self.from_back[0..self.from_back_len],
            .front => self.from_front[0..self.from_front_len],
            .left => self.from_left[0..self.from_left_len],
            .right => self.from_right[0..self.from_right_len],
        };
    }

    /// Set the clip that gets up from `side` (truncated at 63 bytes).
    pub fn setClip(self: *Ragdoll, side: Side, text: []const u8) void {
        switch (side) {
            .back => self.from_back_len = store(&self.from_back, text),
            .front => self.from_front_len = store(&self.from_front, text),
            .left => self.from_left_len = store(&self.from_left, text),
            .right => self.from_right_len = store(&self.from_right, text),
        }
    }

    /// The collision layer's name; empty for its capsule's.
    pub fn getLayer(self: *const Ragdoll) []const u8 {
        return self.layer[0..self.layer_len];
    }

    /// The bones that hang loose, as written.
    pub fn getLoose(self: *const Ragdoll) []const u8 {
        return self.loose[0..self.loose_len];
    }

    /// Set the bones that hang loose (truncated at 159 bytes).
    pub fn setLoose(self: *Ragdoll, text: []const u8) void {
        self.loose_len = store(&self.loose, text);
    }

    /// The joints that are known.
    /// What a film has it do now.
    pub fn heldAs(self: *const Ragdoll) Held {
        return if (self.held_steps > 0) self.held else .free;
    }

    /// Whether a film has said so in this very step.
    pub fn isAsked(self: *const Ragdoll) bool {
        return self.held_steps == steps_held;
    }

    pub fn list(self: *const Ragdoll) []const JointTurn {
        return self.joints[0..@min(self.joint_count, max_parts)];
    }

    /// Go limp from here on, whatever it was doing.
    pub fn fall(self: *Ragdoll) void {
        if (self.state == .limp) return;
        self.state = .limp;
        self.time = 0;
        self.settled = false;
        self.joint_count = 0;
    }

    /// Get up from where it lies, as soon as there is room to stand. Nothing
    /// while it is not limp.
    pub fn rise(self: *Ragdoll) void {
        if (self.state != .limp) return;
        self.state = .getting_up;
        self.time = 0;
    }

    /// Forget everything the engine kept of a fall: its clips have it again.
    pub fn clearState(self: *Ragdoll) void {
        const clean = Ragdoll{};
        self.state = .animated;
        self.time = 0;
        self.side = clean.side;
        self.settled = false;
        self.position = clean.position;
        self.rotation = clean.rotation;
        self.joints = clean.joints;
        self.joint_count = 0;
    }

    fn store(buffer: []u8, text: []const u8) u8 {
        const length = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..length], text[0..length]);
        @memset(buffer[length..], 0);
        return @intCast(length);
    }
};

/// Whether `candidate`, `steps` above a character's model, is what moves it: a
/// `CharacterBody` anywhere, or a body or a `NavAgent` on the model itself or
/// right above it, on what draws nothing of its own (a car draws itself, and its
/// driver's fall is not its).
pub fn carries(world: *const World, candidate: Entity, steps: u32) bool {
    if (world.getComponent(candidate, character_body.CharacterBody) != null) return true;
    if (!world.hasComponent(candidate, rigid_body.RigidBody) and !world.hasComponent(candidate, nav_agent.NavAgent)) return false;
    if (steps == 0) return true;
    return steps == 1 and world.getComponent(candidate, mesh_renderer.MeshRenderer) == null and
        world.getComponent(candidate, vehicle.Vehicle) == null;
}

/// What carries `entity`'s character: the nearest of it and what is above it
/// that moves it, or itself.
pub fn carrierOf(world: *const World, entity: Entity) Entity {
    var at: ?Entity = entity;
    var steps: u32 = 0;
    while (at) |candidate| : ({
        at = world.getParent(candidate);
        steps += 1;
    }) {
        if (steps > 64) break;
        if (carries(world, candidate, steps)) return candidate;
    }
    return entity;
}

/// Whether the character `entity` is or carries falls or lies.
pub fn lies(world: *const World, entity: Entity) bool {
    const owner = below(world, entity) orelse return false;
    return world.getComponent(owner, Ragdoll).?.state == .limp;
}

/// What moves the character `owner` along: its model, and what carries it, or
/// what is right above a model nothing carries and draws nothing of its own (a
/// horse goes on without the rider who fell off it).
pub fn moversOf(world: *const World, owner: Entity) [2]Entity {
    const carrier = carrierOf(world, owner);
    if (carrier != owner) return .{ owner, carrier };
    const above = world.getParent(owner) orelse return .{ owner, owner };
    return .{ owner, if (world.hasComponent(above, mesh_renderer.MeshRenderer)) owner else above };
}

/// The character that is moved when `actor` is (`moversOf`). Null when it is
/// nobody who can fall.
pub fn movedWith(world: *const World, actor: Entity) ?Entity {
    const owner = below(world, actor) orelse return null;
    return if (std.mem.indexOfScalar(Entity, &moversOf(world, owner), actor) != null) owner else null;
}

/// How long `hold` is good for: this step, and what of the next comes before the
/// film is asked again.
const steps_held: u8 = 2;

/// A film has the character of `entity` for this step. One that is to stand and
/// lies is up at once; where another machine decides that, by its word.
pub fn hold(world: *World, entity: Entity, as: Held) void {
    const ragdoll = world.getComponentMut(entity, Ragdoll) orelse return;
    ragdoll.held = as;
    ragdoll.held_steps = steps_held;
    if (as == .up and ragdoll.state != .animated and !isLed(world, entity)) ragdoll.clearState();
}

/// The entity whose `Ragdoll` a script means by `entity`: itself, or the
/// nearest below it (a script sits on what walks, and the model is its child).
pub fn below(world: *const World, entity: Entity) ?Entity {
    if (world.getComponent(entity, Ragdoll) != null) return entity;
    var waiting: [64]Entity = undefined;
    waiting[0] = entity;
    var count: usize = 1;
    var next: usize = 0;
    while (next < count) : (next += 1) {
        for (world.getChildren(waiting[next]) orelse continue) |child| {
            if (world.getComponent(child, Ragdoll) != null) return child;
            if (count == waiting.len) continue;
            waiting[count] = child;
            count += 1;
        }
    }
    return null;
}

/// The entity whose `ActiveRagdoll` is the strength of `entity`: its own, else
/// that of the skinned character it is or carries, which stands by it.
pub fn strengthOn(world: *const World, entity: Entity) Entity {
    if (world.getComponent(entity, ActiveRagdoll) != null) return entity;
    return below(world, entity) orelse entity;
}

/// **What each one did since the last frame, as events**: physics has written
/// it on the component, and here it becomes something a reaction row hears.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(Ragdoll)) |entity| {
        const ragdoll = ctx.world.getComponentMut(entity, Ragdoll) orelse continue;
        ragdoll.held_steps -|= 1;
        const known = ragdoll.told_pushes != null;
        if (ragdoll.told_pushes) |told| if (told != ragdoll.pushes) tell(ctx, entity, hit_event, math.length3(ragdoll.push)[0]);
        ragdoll.told_pushes = ragdoll.pushes;
        const now: Told = switch (ragdoll.state) {
            .animated => .stands,
            .limp => if (ragdoll.settled) .lies else .falls,
            // Told to in this very tick, it lies there yet.
            .getting_up => if (ragdoll.time > 0) .rises else if (ragdoll.settled) .lies else .falls,
        };
        const before = ragdoll.told;
        if (now == before) continue;
        // It stood by the word of a host this game has left since: the rest of
        // its way up is no news.
        if (known and before == .stands and now == .rises) continue;
        ragdoll.told = now;
        // One found lying (a save, a player who came late) fell before.
        if (!known and ragdoll.time > 3 * dt) continue;
        const name = switch (now) {
            .stands => up_event,
            .falls => if (before == .lies) continue else fell_event,
            .lies => settled_event,
            .rises => continue,
        };
        tell(ctx, entity, name, 0);
    }
}

fn tell(ctx: *reactions.Context, entity: Entity, name: []const u8, number: f32) void {
    var event = event_bus.Event{ .kind = .custom, .source = carrierOf(ctx.world, entity), .other = entity, .number = number };
    event.setName(name);
    ctx.bus.emit(event);
}

const joint_fields = [_]FieldDescriptor{
    .{ .name = "part", .display_name = "Part", .field_type = .int, .min = 0, .max = max_parts - 1, .tooltip = "The part's place in the body; the pelvis is 0." },
    .{ .name = "turn", .display_name = "Turn", .field_type = .vec4, .quaternion = true, .tooltip = "How far it is turned from the part above it, counted from the rest pose." },
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "body", .display_name = "Body File", .field_type = .string, .len_field = "body_len", .omit_default = true, .tooltip = "The physics body's file, assets/<model>.body.json. Empty: the one beside the model, or one fitted as it loads (make_body saves it, to correct by hand)." },
    .{ .name = "state", .display_name = "State", .field_type = .enum_field, .tooltip = "animated plays the clips; limp falls and lies as a body does; getting_up rises from where it lies and plays on." },
    .{ .name = "knock_down", .display_name = "Knock Down", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .tooltip = "The push that knocks it over, as the speed in m/s it gives the whole body (2 is a hard shove). A weaker one only rocks the part it hits. 0: no push knocks it over." },
    .{ .name = "get_up_after", .display_name = "Get Up After", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.05, .tooltip = "Seconds it lies still before it gets up by itself. 0: it lies there until it is told to." },
    .{ .name = "from_back", .display_name = "From Back", .field_type = .string, .len_field = "from_back_len", .tooltip = "The clip that gets up from its back. Empty: it rises without one." },
    .{ .name = "from_front", .display_name = "From Front", .field_type = .string, .len_field = "from_front_len", .tooltip = "The clip that gets up from its belly or face." },
    .{ .name = "from_left", .display_name = "From Left", .field_type = .string, .len_field = "from_left_len", .omit_default = true, .tooltip = "The clip that gets up from its left side. Empty: the nearer of back and front." },
    .{ .name = "from_right", .display_name = "From Right", .field_type = .string, .len_field = "from_right_len", .omit_default = true, .tooltip = "The clip that gets up from its right side. Empty: the nearer of back and front." },
    .{ .name = "blend", .display_name = "Blend", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds from the pose it lies in to the get-up clip's (more when a limb has far to go), and from the clip's end to what plays after." },
    .{ .name = "recover", .display_name = "Recover", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds a pushed part takes to come back into the clip. A shorter one is a smaller swing." },
    .{ .name = "rock", .display_name = "Rock", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .omit_default = true, .tooltip = "How far a push that doesn't knock it over rocks what it hits: 0 not at all, 1 as its weight says, 2 as from twice the push." },
    .{ .name = "loose", .display_name = "Loose", .field_type = .string, .len_field = "loose_len", .omit_default = true, .tooltip = "Bones that hang loose while the clips play, each with all below it: LeftUpperArm, or Tail 0.5 for one held half. Set or cleared at any time." },
    .{ .name = "stiffness", .display_name = "Stiffness", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .omit_default = true, .tooltip = "How much of a part's weight its joint still holds while limp: 0 is a rag, 0.1 a sleeper, 1 stands stiff." },
    .{ .name = "hit_shapes", .display_name = "Hit Shapes", .field_type = .bool, .omit_default = true, .tooltip = "While it is animated, rays hit its parts (and say which bone) in place of its capsule. Off: they hit the capsule, and nothing is spent on it." },
    .{ .name = "mass", .display_name = "Mass", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 0.5, .omit_default = true, .tooltip = "What the whole body weighs, in kg. 0: what its file says." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .omit_default = true, .tooltip = "The collision layer it falls on, by name. Empty: its capsule's or collider's. Declared in project.json under collision." },
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds in this state; once it lies still, the seconds until it did. Kept by the engine." },
    .{ .name = "side", .display_name = "Side", .field_type = .enum_field, .omit_default = true, .tooltip = "The side it lies on. Kept by the engine." },
    .{ .name = "settled", .display_name = "Settled", .field_type = .bool, .omit_default = true, .tooltip = "Limp and lying still. Kept by the engine." },
    .{ .name = "position", .display_name = "Position", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "Where its pelvis is, in the world, while it is not animated. Kept by the engine." },
    .{ .name = "rotation", .display_name = "Rotation", .field_type = .vec4, .quaternion = true, .omit_default = true, .tooltip = "How its pelvis is turned, in the world. Kept by the engine." },
    .{ .name = "puts", .display_name = "Puts", .field_type = .int, .min = 0, .max = 255, .omit_default = true, .tooltip = "How often the game has put it elsewhere while it lay or got up, counted round from 0 to 255. Kept by the engine." },
    .{ .name = "pushes", .display_name = "Pushes", .field_type = .int, .min = 0, .max = 255, .omit_default = true, .tooltip = "How many pushes have rocked it, counted round from 0 to 255. Kept by the engine." },
    .{ .name = "pushed_part", .display_name = "Pushed Part", .field_type = .int, .min = 0, .max = max_parts - 1, .omit_default = true, .tooltip = "The part the last of them hit. Kept by the engine." },
    .{ .name = "push", .display_name = "Push", .field_type = .vec3, .speed = 0.1, .omit_default = true, .tooltip = "How hard, in kg m/s, in the world. Kept by the engine." },
};

pub const rows = [_]RowsDescriptor{
    .{ .name = "joints", .display_name = "Joints", .row_name = "Joint", .count_field = "joint_count", .fields = &joint_fields, .omit_default = true, .tooltip = "How the parts are bent: the ones that carry it while it falls, all of them at rest. Kept by the engine." },
};

pub const meta = component_meta.describeWithRows(Ragdoll, .{
    .name = "Ragdoll",
    .category = "Animation",
    .description = "On a skinned model: rays hit its bones, a push rocks a part, a hard one knocks it limp, and it gets up where it lies.",
    .also = "fall limp corpse dead die knock down faint collapse",
}, &fields, &rows);

test {
    std.testing.refAllDecls(@This());
}
