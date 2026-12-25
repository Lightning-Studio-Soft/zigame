//! **LimbIk** — hands and feet on whatever they reach (docs/RENDERING.md →
//! "Animation" → "Limb IK").
//!
//! Each row is a **limb**: an end bone (a hand, a foot, the head) and the
//! bones above it that bend. A limb `reach`es a point a script names, or
//! `find`s a surface by casting toward one, of any angle; its palm or sole
//! turns to the surface there and its fingers close until they touch. Where
//! it arrives it **plants**: the point is held in the world while the body
//! moves, until the limb is pulled `step` away from where it wants to be, and
//! then it **steps** there in an arc, so nothing slides. When a limb cannot
//! reach, the body (`body`, the hips by default) moves toward it, up to
//! `body_reach`; a bone is never stretched. The head and eyes **look at** a
//! point or an entity, each listed bone within its own limit.
//!
//! **State is data.** Where a limb is held or going (`goal`), whether it is
//! planted, a running step and how far it has faded in are fields, left out
//! of a scene file at their defaults: a save, a rollback and a network
//! snapshot resume a climb in the middle of a step. What the tick measures
//! (`reach`, `gap`, `drift`, `palm`, `surface`, `touching`) is runtime only;
//! the `limb_stats` tool and `zigame.animation.limb` report it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const math = @import("../math/vec.zig");

/// One field of the component, as the registry describes it.
pub const FieldDescriptor = component_meta.FieldDescriptor;
/// The limbs table, as the registry describes it.
pub const RowsDescriptor = component_meta.RowsDescriptor;
/// An entity id (`look_entity`).
pub const Entity = sparse_set.Entity;
const Vec = math.Vec;

/// Most limbs one character has.
pub const max_limbs: usize = 8;

/// Where a limb's goal comes from.
pub const LimbMode = enum(u8) {
    /// None: the clip has the limb (a planted one lets go and fades out).
    free = 0,
    /// `target`, with `normal` the surface's normal there.
    reach = 1,
    /// The surface a ray finds: along `cast` through `target`, or from the
    /// limb's first joint through `target` when `cast` is zero.
    find = 2,
};

/// One limb.
pub const Limb = struct {
    /// What scripts call it (`zigame.animation.reach(self, "LeftHand", …)`).
    name: [24]u8 = @splat(0),
    name_len: u8 = 0,
    /// The end bone: a hand, a foot, the head.
    bone: [32]u8 = @splat(0),
    bone_len: u8 = 0,
    /// How many bones above it bend: 2 for an arm or a leg (exact), more for
    /// a spine, a tail, a tentacle.
    bends: u8 = 2,
    mode: LimbMode = .free,
    /// `reach`: the point (world); `find`: the point to cast toward.
    target: Vec = .{ 0, 0, 0, 0 },
    /// `reach`: the surface's normal at `target` (world); zero leaves the end
    /// bone's turn to the clip.
    normal: Vec = .{ 0, 0, 0, 0 },
    /// `find`: the direction to cast along through `target` (world); zero
    /// casts from the limb's first joint.
    cast: Vec = .{ 0, 0, 0, 0 },
    /// How much of the IK shows, 0 to 1.
    weight: f32 = 1,
    /// Seconds to blend in or out.
    fade: f32 = 0.2,
    /// Which way the elbow or knee points (the model's space); zero keeps the
    /// clip's bend.
    pole: Vec = .{ 0, 0, 0, 0 },
    /// Which way the palm or sole faces when the model stands at rest (its
    /// space).
    sole: Vec = .{ 0, -1, 0, 0 },
    /// Where the palm's or sole's middle is from the end bone at rest (the
    /// model's space): what touches the surface.
    pad: Vec = .{ 0, 0, 0, 0 },
    /// The most the palm or sole turns from the clip's, degrees: 180, it
    /// always lies flat to the surface; less keeps more of the clip's hand.
    turn: f32 = 180,
    /// The most each bone of a longer chain turns from the clip's, degrees.
    bend: f32 = 45,
    /// Each bone of a longer chain also keeps within its joint in the model's
    /// body.
    limits: bool = false,
    /// The first joint of each finger, separated by commas.
    fingers: [128]u8 = @splat(0),
    fingers_len: u8 = 0,
    /// The most each finger joint closes looking for a touch, degrees.
    curl: f32 = 90,
    /// How far each finger joint closes when there is nothing to touch.
    grip: f32 = 20,
    /// Plants where it arrives.
    plant: bool = true,
    /// Pulled this far (metres) from where it wants to be, a planted limb
    /// steps there.
    step: f32 = 0.3,
    /// Seconds a step takes.
    step_time: f32 = 0.3,
    /// How far a step lifts off the surface, metres.
    step_height: f32 = 0.06,
    /// How thick the limb's bones are, metres: on the way to its point they
    /// keep this far from anything they pass (0: their centre lines do). The
    /// end bone is kept clear from its joint to its `pad` and to its top over
    /// it: a tip that may touch (toes, fingertips) is where the pad goes.
    radius: f32 = 0,

    /// **State.** Whether it is planted; where it is held, or going (world);
    /// the surface's normal there.
    planted: bool = false,
    goal: Vec = .{ 0, 0, 0, 0 },
    goal_normal: Vec = .{ 0, 0, 0, 0 },
    /// A running step: seconds left, and where it left from.
    step_left: f32 = 0,
    step_from: Vec = .{ 0, 0, 0, 0 },
    step_from_normal: Vec = .{ 0, 0, 0, 0 },
    /// Handed back from bones turned by hand: how far from `goal` its end was
    /// then (world). It goes there as its bones do.
    owed: Vec = .{ 0, 0, 0, 0 },
    /// How much of the IK shows now, fading toward `weight`.
    shown: f32 = 0,
    /// Held, or going, short of the point it wants: at the nearest point of
    /// the same surface where its bones clear what lies between (a ledge's
    /// lip), until the point it wants clears; then it steps there.
    stand_in: bool = false,
    /// How far its end bone is turned about the surface's normal from the
    /// clip's, degrees: chosen where it arrives (pointing away from its
    /// chain's first joint when the clip's way would pass a bone through
    /// something), held while it is planted, eased over a step.
    twist: f32 = 0,
    /// How much of its turn to the surface the end bone leaves out, 0 to 1:
    /// 0 flat to it; more where flat would pass it through something (toes
    /// perched on a hold that slopes into the wall). Chosen, held and eased
    /// as `twist` is.
    perch: f32 = 0,

    /// **Runtime only** (never saved): what the last tick measured.
    /// The goal's distance from the chain's first joint over its length.
    reach_ratio: f32 = 0,
    /// The contact's distance from its goal, metres.
    gap: f32 = 0,
    /// How far a planted contact moved since the tick before, metres: only
    /// across two ticks of the same plant (`contact_held`), never the tick a
    /// step lands or a script plants it somewhere.
    drift: f32 = 0,
    /// The angle between the palm or sole and the surface, degrees (-1: no
    /// surface).
    palm: f32 = -1,
    /// The contact's distance above the surface along its normal, metres
    /// (NaN: not measured).
    surface: f32 = std.math.nan(f32),
    /// Fingers that touch something.
    touching: u8 = 0,
    /// The contact point, world.
    contact: Vec = .{ 0, 0, 0, 0 },
    has_contact: bool = false,
    /// `contact` was measured planted, on the plant the limb holds now.
    contact_held: bool = false,
    /// `find` found a surface on the last tick.
    found: bool = false,
    /// The model has no such bone, or it has too few above it.
    missing: bool = false,
    /// The point it wants would put one of its bones through something (it
    /// holds or goes to its stand-in instead).
    blocked: bool = false,
    /// How far this tick's goal was moved out of what a step would pass
    /// through, metres.
    pushed: f32 = 0,

    /// The limb's name.
    pub fn getName(self: *const Limb) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Set the name (truncated at 23 bytes).
    pub fn setName(self: *Limb, text: []const u8) void {
        self.name_len = store(&self.name, text);
    }

    /// The end bone's name.
    pub fn getBone(self: *const Limb) []const u8 {
        return self.bone[0..self.bone_len];
    }

    /// Set the end bone (truncated at 31 bytes).
    pub fn setBone(self: *Limb, text: []const u8) void {
        self.bone_len = store(&self.bone, text);
    }

    /// The finger list as written.
    pub fn getFingers(self: *const Limb) []const u8 {
        return self.fingers[0..self.fingers_len];
    }

    /// Set the finger list (truncated at 127 bytes).
    pub fn setFingers(self: *Limb, text: []const u8) void {
        self.fingers_len = store(&self.fingers, text);
    }

    /// Reach for `point`; the surface there faces `normal` (zero: no turn). A
    /// new point lets go of the old one: the limb steps there. The same point
    /// again changes nothing, so a script may say it every frame.
    pub fn reachFor(self: *Limb, point: Vec, normal: Vec) void {
        if (self.mode != .reach or moved(self.target, point)) self.letGo();
        self.mode = .reach;
        self.target = point;
        self.normal = normal;
    }

    /// Find a surface near `point`: along `direction` (zero: from the limb's
    /// first joint). A new point lets go of the old one, as `reachFor`.
    pub fn findNear(self: *Limb, point: Vec, direction: Vec) void {
        if (self.mode != .find or moved(self.target, point) or moved(self.cast, direction)) self.letGo();
        self.mode = .find;
        self.target = point;
        self.cast = direction;
    }

    fn moved(from: Vec, to: Vec) bool {
        return math.length3(to - from)[0] > 0.01;
    }

    fn letGo(self: *Limb) void {
        self.planted = false;
        self.contact_held = false;
        self.stand_in = false;
        self.twist = 0;
        self.perch = 0;
    }

    /// Plant at `point` (the surface facing `normal`) now.
    pub fn plantAt(self: *Limb, point: Vec, normal: Vec) void {
        self.planted = true;
        self.contact_held = false;
        self.stand_in = false;
        self.twist = 0;
        self.perch = 0;
        self.step_left = 0;
        self.goal = point;
        self.goal_normal = normal;
    }

    /// Let go: the clip takes the limb back over `fade`.
    pub fn release(self: *Limb) void {
        self.mode = .free;
        self.planted = false;
        self.contact_held = false;
        self.stand_in = false;
        self.twist = 0;
        self.perch = 0;
        self.step_left = 0;
    }

    /// Whether a step is running.
    pub fn stepping(self: *const Limb) bool {
        return self.step_left > 0;
    }

    fn store(buffer: []u8, text: []const u8) u8 {
        const length = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..length], text[0..length]);
        @memset(buffer[length..], 0);
        return @intCast(length);
    }
};

const limb_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What scripts call this limb (zigame.animation.reach)." },
    .{ .name = "bone", .display_name = "Bone", .field_type = .string, .len_field = "bone_len", .tooltip = "The end bone: a hand, a foot, the head." },
    .{ .name = "bends", .display_name = "Bends", .field_type = .int, .min = 1, .max = 24, .tooltip = "How many bones above it bend: 2 for an arm or a leg, more for a spine, a tail or a tentacle." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "free leaves the limb to the clip; reach goes to Target; find goes to the surface a ray finds near Target." },
    .{ .name = "target", .display_name = "Target", .field_type = .vec3, .speed = 0.01, .tooltip = "reach: the point, in the world; find: the point to cast toward." },
    .{ .name = "normal", .display_name = "Normal", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "reach: the surface's normal at Target; zero leaves the palm's turn to the clip." },
    .{ .name = "cast", .display_name = "Cast", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "find: the direction to cast along through Target; zero casts from the limb's first joint." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the IK shows: 0 is the clip, 1 all of it." },
    .{ .name = "fade", .display_name = "Fade", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds to blend in or out." },
    .{ .name = "pole", .display_name = "Pole", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "Which way the elbow or knee points, in the model's space; zero keeps the clip's bend." },
    .{ .name = "sole", .display_name = "Sole", .field_type = .vec3, .speed = 0.01, .tooltip = "Which way the palm or sole faces when the model stands at rest, in its space." },
    .{ .name = "pad", .display_name = "Pad", .field_type = .vec3, .speed = 0.001, .omit_default = true, .tooltip = "Where the palm's or sole's middle is from the end bone at rest, in metres in the model's space: what touches." },
    .{ .name = "turn", .display_name = "Turn", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1, .tooltip = "The most the palm or sole turns from the clip's, in degrees (180: always flat to the surface)." },
    .{ .name = "bend", .display_name = "Bend", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "The most each bone of a longer chain turns from the clip's, in degrees." },
    .{ .name = "limits", .display_name = "Limits", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Each bone of a chain longer than 2 also keeps within its joint in the model's body (make_body writes them to a file), and all of them share the bend." },
    .{ .name = "fingers", .display_name = "Fingers", .field_type = .string, .len_field = "fingers_len", .omit_default = true, .tooltip = "The first joint of each finger, separated by commas: they close until they touch." },
    .{ .name = "curl", .display_name = "Curl", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "The most each finger joint closes looking for a touch, in degrees." },
    .{ .name = "grip", .display_name = "Grip", .field_type = .float, .min = 0.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "How far each finger joint closes when there is nothing to touch, in degrees." },
    .{ .name = "plant", .display_name = "Plant", .field_type = .bool, .tooltip = "Plants where it arrives and holds the point while the body moves." },
    .{ .name = "step", .display_name = "Step", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Pulled this far from where it wants to be, in metres, a planted limb steps there." },
    .{ .name = "step_time", .display_name = "Step Time", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds a step takes." },
    .{ .name = "step_height", .display_name = "Step Height", .field_type = .float, .min = 0.0, .max = 2.0, .speed = 0.01, .tooltip = "How far a step lifts off the surface, in metres." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.005, .omit_default = true, .tooltip = "How thick the limb's bones are, in metres: on the way to its point they keep this far from anything they pass (0: their centre lines do)." },
    .{ .name = "planted", .display_name = "Planted", .field_type = .bool, .omit_default = true, .tooltip = "Holding its goal in the world. Kept by the engine; zigame.animation.plant plants it too." },
    .{ .name = "goal", .display_name = "Goal", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "Where it is held, or going, in the world. Kept by the engine." },
    .{ .name = "goal_normal", .display_name = "Goal Normal", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "The surface's normal at its goal. Kept by the engine." },
    .{ .name = "step_left", .display_name = "Step Left", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds left of the running step (0: none). Kept by the engine." },
    .{ .name = "step_from", .display_name = "Step From", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "Where the running step left from. Kept by the engine." },
    .{ .name = "step_from_normal", .display_name = "Step From Normal", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "The surface's normal it stepped from. Kept by the engine." },
    .{ .name = "owed", .display_name = "Owed", .field_type = .vec3, .speed = 0.01, .omit_default = true, .since = "1.1.0", .tooltip = "How far from its goal its end was when it came back from being turned by hand; it goes there as its bones do. Kept by the engine." },
    .{ .name = "shown", .display_name = "Shown", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "How much of the IK shows now, fading toward Weight. Kept by the engine." },
    .{ .name = "stand_in", .display_name = "Stand In", .field_type = .bool, .omit_default = true, .tooltip = "Held short of the point it wants, where its bones clear what lies between (a ledge's lip), until that point clears. Kept by the engine." },
    .{ .name = "twist", .display_name = "Twist", .field_type = .float, .min = -180.0, .max = 180.0, .speed = 1, .omit_default = true, .tooltip = "How far its end bone is turned about the surface's normal from the clip's, in degrees: away from its first joint where the clip's way is blocked. Kept by the engine." },
    .{ .name = "perch", .display_name = "Perch", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "How much of its turn to the surface the end bone leaves out (0: flat to it), where flat would pass it through something. Kept by the engine." },
};

/// The component: up to 8 limbs, the body that follows them, and the bones
/// that look (docs/RENDERING.md → "Limb IK").
pub const LimbIk = struct {
    limbs: [max_limbs]Limb = @splat(.{}),
    limb_count: u8 = 0,
    /// The bone the body moves by when a limb cannot reach. Empty: the
    /// skin's root joint (the hips).
    body: [32]u8 = @splat(0),
    body_len: u8 = 0,
    /// How far the body may move toward what a limb cannot reach, metres.
    body_reach: f32 = 0.25,
    /// How fast it moves there, metres a second.
    body_speed: f32 = 1.5,
    /// **State:** how far it has moved (the model's space).
    offset: Vec = .{ 0, 0, 0, 0 },
    /// The bones that look, each with the most it turns in degrees:
    /// `Neck 30, Head 50, LeftEye 25, RightEye 25`.
    look_bones: [96]u8 = @splat(0),
    look_bones_len: u8 = 0,
    /// The point looked at (world).
    look_target: Vec = .{ 0, 0, 0, 0 },
    /// An entity looked at instead (its position), when set.
    look_entity: Entity = sparse_set.null_entity,
    /// 0 looks where the clip does, 1 at the target.
    look_weight: f32 = 0,
    /// Off: the clip plays untouched.
    enabled: bool = true,

    /// The limbs in use.
    pub fn list(self: *const LimbIk) []const Limb {
        return self.limbs[0..@min(self.limb_count, max_limbs)];
    }

    /// The same, to change.
    pub fn listMut(self: *LimbIk) []Limb {
        return self.limbs[0..@min(self.limb_count, max_limbs)];
    }

    /// The limb called `name`, the first one listed; null when none is.
    pub fn find(self: *LimbIk, name: []const u8) ?*Limb {
        for (self.listMut()) |*limb| {
            if (std.mem.eql(u8, limb.getName(), name)) return limb;
        }
        return null;
    }

    /// Append a limb (null past `max_limbs`) — for code and tests.
    pub fn add(self: *LimbIk, name: []const u8, bone: []const u8) ?*Limb {
        if (self.limb_count >= max_limbs) return null;
        const limb = &self.limbs[self.limb_count];
        limb.* = .{};
        limb.setName(name);
        limb.setBone(bone);
        self.limb_count += 1;
        return limb;
    }

    /// The `body` bone's name (empty: the hips).
    pub fn getBody(self: *const LimbIk) []const u8 {
        return self.body[0..self.body_len];
    }

    /// Set the `body` bone's name (cut to fit 32 bytes).
    pub fn setBody(self: *LimbIk, text: []const u8) void {
        self.body_len = Limb.store(&self.body, text);
    }

    /// The `look_bones` text, as written.
    pub fn getLookBones(self: *const LimbIk) []const u8 {
        return self.look_bones[0..self.look_bones_len];
    }

    /// Set the `look_bones` text (cut to fit 96 bytes).
    pub fn setLookBones(self: *LimbIk, text: []const u8) void {
        self.look_bones_len = Limb.store(&self.look_bones, text);
    }

    /// Look at `point` by `weight`.
    pub fn lookAt(self: *LimbIk, point: Vec, weight: f32) void {
        self.look_target = point;
        self.look_entity = sparse_set.null_entity;
        self.look_weight = weight;
    }
};

/// The `limbs` table's descriptor.
pub const rows = [_]RowsDescriptor{
    .{
        .name = "limbs",
        .display_name = "Limbs",
        .row_name = "Limb",
        .count_field = "limb_count",
        .fields = &limb_fields,
        .tooltip = "The arms, legs or spines that reach: up to 8.",
    },
};

/// The component's own fields, the limbs table aside.
pub const fields = [_]FieldDescriptor{
    .{ .name = "body", .display_name = "Body", .field_type = .string, .len_field = "body_len", .omit_default = true, .tooltip = "The bone the body moves by when a limb cannot reach. Empty: the skin's root joint (the hips)." },
    .{ .name = "body_reach", .display_name = "Body Reach", .field_type = .float, .min = 0.0, .max = 5.0, .speed = 0.01, .tooltip = "How far the body may move toward what a limb cannot reach, in metres (0: never)." },
    .{ .name = "body_speed", .display_name = "Body Speed", .field_type = .float, .min = 0.0, .max = 50.0, .speed = 0.01, .tooltip = "How fast it moves there, in metres a second." },
    .{ .name = "offset", .display_name = "Body Offset", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "How far the body has moved, in the model's space. Kept by the engine." },
    .{ .name = "look_bones", .display_name = "Look Bones", .field_type = .string, .len_field = "look_bones_len", .omit_default = true, .tooltip = "The bones that look, each with the most it turns in degrees: Neck 30, Head 50, LeftEye 25, RightEye 25." },
    .{ .name = "look_target", .display_name = "Look At", .field_type = .vec3, .speed = 0.01, .omit_default = true, .tooltip = "The point looked at, in the world." },
    .{ .name = "look_entity", .display_name = "Look At Entity", .field_type = .entity, .omit_default = true, .tooltip = "An entity looked at instead of the point." },
    .{ .name = "look_weight", .display_name = "Look Weight", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .tooltip = "0 looks where the clip does, 1 at the target." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off plays the clip untouched." },
};

/// What the registry knows of `LimbIk`.
pub const meta = component_meta.describeWithRows(LimbIk, .{
    .name = "LimbIk",
    .category = "Animation",
    .description = "Hands and feet that climb: each reaches a point or finds a surface of any angle (a wall, a hold, a ledge), palm or sole turned to it, fingers closing, planted without sliding; the body follows what a limb cannot reach, and the head and eyes look at things.",
}, &fields, &rows);

/// What `look_bones` says, one bone at a time: its name and limit in degrees
/// (a bare name turns at most 45°).
pub const LookBones = struct {
    parts: std.mem.SplitIterator(u8, .scalar),

    /// One look bone: its name and the most it turns, degrees.
    pub const Named = struct { name: []const u8, degrees: f32 };

    /// Read `text`, a `look_bones` value.
    pub fn init(text: []const u8) LookBones {
        return .{ .parts = std.mem.splitScalar(u8, text, ',') };
    }

    /// The next bone, or null after the last.
    pub fn next(self: *LookBones) ?Named {
        while (self.parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            const space = std.mem.lastIndexOfAny(u8, trimmed, " \t") orelse return .{ .name = trimmed, .degrees = 45 };
            const number = std.fmt.parseFloat(f32, trimmed[space + 1 ..]) catch return .{ .name = trimmed, .degrees = 45 };
            const name = std.mem.trim(u8, trimmed[0..space], " \t");
            if (name.len == 0) continue;
            return .{ .name = name, .degrees = std.math.clamp(number, 0, 180) };
        }
        return null;
    }
};

/// What `fingers` says, one finger root at a time.
pub const FingerNames = struct {
    parts: std.mem.SplitIterator(u8, .scalar),

    /// Read `text`, a `fingers` value.
    pub fn init(text: []const u8) FingerNames {
        return .{ .parts = std.mem.splitScalar(u8, text, ',') };
    }

    /// The next finger root's name, or null after the last.
    pub fn next(self: *FingerNames) ?[]const u8 {
        while (self.parts.next()) |part| {
            const name = std.mem.trim(u8, part, " \t\r\n");
            if (name.len > 0) return name;
        }
        return null;
    }
};

test {
    _ = @import("limb_ik_tests.zig");
}
