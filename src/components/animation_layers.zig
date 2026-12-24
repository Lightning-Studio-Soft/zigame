//! **AnimationLayers** — more clips over the one an `Animator` plays
//! (docs/RENDERING.md → "Animation" → "Layers"): legs climb while the arms
//! swing a sword, a breath or a recoil on top of any pose.
//!
//! The `Animator` is the base. Each row is a **layer** laid over it, the first
//! row first: what it plays (a clip, or a `BlendTree` by its name), how much of
//! it (`weight`), on which bones (`bones`), and whether it takes the pose's
//! place (`override`) or adds its own movement to it (`additive`). A layer has
//! its own clock, and a change of its `clip` cross-fades over `fade` seconds;
//! an empty `clip` plays nothing, so a layer fades in from nothing and out to
//! nothing too.
//!
//! **Two layers, two trees.** An entity holds one `BlendTree`; a layer also
//! finds a tree by name on the entity's children (one with no `Animator` of
//! its own — that tree is its own character's).
//!
//! The clock and the running fade are fields like `Animator.time`, so a saved
//! game, the network and a rollback resume in the middle of a fade. What the
//! tick remembers to notice a change of clip is runtime state.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// How many layers one character plays over its `Animator`.
pub const max_layers: usize = 8;

/// Bytes of a layer's `bones` list, the NUL included.
pub const bones_capacity: usize = 160;

/// What a layer does to the pose under it.
pub const LayerMode = enum(u8) {
    /// Takes its place on the layer's bones, by `weight`.
    override = 0,
    /// Adds how far the clip has moved from its first frame (or `reference`'s).
    additive = 1,
};

/// One layer.
pub const Layer = struct {
    /// What scripts call it (`zigame.animation.set_layer(self, "Arms", …)`).
    name: [32]u8 = @splat(0),
    name_len: u8 = 0,
    /// The clip it plays, or a `BlendTree`'s name. Empty: nothing.
    clip: [64]u8 = @splat(0),
    clip_len: u8 = 0,
    /// How much of it shows: 0 is no layer at all, 1 all of it.
    weight: f32 = 1,
    /// The bones it moves: names, separated by commas, each with everything
    /// under it; `-Name` leaves one out, with everything under it. Empty: all.
    bones: [bones_capacity]u8 = @splat(0),
    bones_len: u8 = 0,
    mode: LayerMode = .override,
    /// `additive` only: the clip whose first frame the movement is measured
    /// from. Empty: the layer's own clip.
    reference: [64]u8 = @splat(0),
    reference_len: u8 = 0,
    /// Plays faster or slower than the file says; negative plays backwards.
    speed: f32 = 1,
    loop: bool = true,
    /// Seconds to cross-fade when `clip` changes while playing; 0 cuts.
    fade: f32 = 0.15,
    /// Whether its clock runs. `Animator.playing` is the base clip's alone.
    playing: bool = true,
    /// Seconds into the clip. A new clip starts from 0 unless the same write
    /// sets `time` as well.
    time: f32 = 0,
    /// The clip's own travel moves the entity (`Animator.root_motion`), by
    /// this layer's weight. Off, only the base clip's does.
    root_motion: bool = false,

    /// **The running fade.** What is fading out ("" when the layer fades in
    /// from nothing), its clock, and the seconds left (0: none is running).
    from_clip: [64]u8 = @splat(0),
    from_clip_len: u8 = 0,
    from_time: f32 = 0,
    from_speed: f32 = 1,
    from_loop: bool = true,
    fade_left: f32 = 0,

    /// Runtime only (never serialised): the layer as the last tick left it —
    /// how a change of `clip` is noticed, and what a fade starts from.
    seen_clip: [64]u8 = @splat(0),
    seen_clip_len: u8 = 0,
    seen_time: f32 = 0,
    seen_speed: f32 = 1,
    seen_loop: bool = true,
    /// Runtime only: a tick has seen this row (a row that just appeared plays
    /// as written, with no fade).
    started: bool = false,
    /// Runtime only: a clip that does not loop has reached its end.
    finished: bool = false,
    /// Runtime only: `root_motion` moved the entity on the last tick.
    moved: bool = false,

    /// **Played once**: at the clip's end the layer goes back to `back_to`, at
    /// `back_time`, with its fade both ways; `loop` is not asked meanwhile.
    once: bool = false,
    back_to: [64]u8 = @splat(0),
    back_to_len: u8 = 0,
    back_time: f32 = 0,
    /// Runtime only: somebody asked for `once` since the last tick, and whether
    /// one was playing on it.
    asked: bool = false,
    seen_once: bool = false,

    /// **Play `text` once from its start** and go back to what the layer
    /// played. In the middle of another one it starts over, and still goes back
    /// to what came before the first.
    pub fn playOnce(self: *Layer, text: []const u8) void {
        const before = self.*;
        self.setClip(text);
        self.time = 0;
        self.playing = true;
        self.askOnce(&before);
    }

    /// The layer as it is now is to be played once; `before` is what it was.
    pub fn askOnce(self: *Layer, before: *const Layer) void {
        self.once = true;
        self.asked = true;
        if (before.once) return;
        self.back_to = before.clip;
        self.back_to_len = before.clip_len;
        self.back_time = before.time;
    }

    /// It plays one clip for good again.
    pub fn endOnce(self: *Layer) void {
        self.once = false;
        self.back_to = @splat(0);
        self.back_to_len = 0;
        self.back_time = 0;
    }

    /// Whether the clip starts again at its end.
    pub fn loops(self: *const Layer) bool {
        return self.loop and !self.once;
    }

    /// The layer's name, without the NUL.
    pub fn getName(self: *const Layer) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Set the name (truncated at 31 bytes).
    pub fn setName(self: *Layer, text: []const u8) void {
        self.name_len = store(&self.name, text);
    }

    /// What it plays: a clip's or a tree's name, "" for nothing.
    pub fn getClip(self: *const Layer) []const u8 {
        return self.clip[0..self.clip_len];
    }

    /// Set what it plays (truncated at 63 bytes). The next tick sees the
    /// change and starts the fade.
    pub fn setClip(self: *Layer, text: []const u8) void {
        self.clip_len = store(&self.clip, text);
    }

    /// The bone list as written.
    pub fn getBones(self: *const Layer) []const u8 {
        return self.bones[0..self.bones_len];
    }

    /// Set the bone list (truncated at 159 bytes).
    pub fn setBones(self: *Layer, text: []const u8) void {
        self.bones_len = store(&self.bones, text);
    }

    /// The additive reference clip, "" for the layer's own.
    pub fn getReference(self: *const Layer) []const u8 {
        return self.reference[0..self.reference_len];
    }

    /// Set the additive reference clip (truncated at 63 bytes).
    pub fn setReference(self: *Layer, text: []const u8) void {
        self.reference_len = store(&self.reference, text);
    }

    /// What is fading out, "" when nothing is.
    pub fn getFromClip(self: *const Layer) []const u8 {
        return self.from_clip[0..self.from_clip_len];
    }

    /// How far the running fade has come, 0 (all the old clip) to 1 (all the
    /// new one); 1 when none is running.
    pub fn fadeWeight(self: *const Layer) f32 {
        if (!(self.fade_left > 0) or !(self.fade > 0)) return 1;
        return 1 - std.math.clamp(self.fade_left / self.fade, 0, 1);
    }

    /// The clip the last tick saw.
    pub fn getSeenClip(self: *const Layer) []const u8 {
        return self.seen_clip[0..self.seen_clip_len];
    }

    fn store(buffer: []u8, text: []const u8) u8 {
        const length = @min(text.len, buffer.len - 1);
        @memcpy(buffer[0..length], text[0..length]);
        @memset(buffer[length..], 0);
        return @intCast(length);
    }
};

const layer_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What scripts call this layer (zigame.animation.set_layer)." },
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "The clip it plays, or a BlendTree's name: this entity's, or a child's that has no Animator. Empty plays nothing." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the layer shows: 0 is no layer at all, 1 all of it." },
    .{ .name = "bones", .display_name = "Bones", .field_type = .string, .len_field = "bones_len", .tooltip = "The bones it moves, separated by commas, each with its children; -Name leaves one out (Spine, -Head is the upper body without the head). Empty moves all." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "override takes the pose's place on its bones; additive adds how far the clip has moved from its first frame." },
    .{ .name = "reference", .display_name = "Reference", .field_type = .string, .len_field = "reference_len", .omit_default = true, .tooltip = "additive: the clip whose first frame the movement is measured from. Empty: its own." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .tooltip = "Playback speed: 2 is twice as fast, negative plays backwards." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .bool, .tooltip = "Start again at the clip's end instead of holding the last pose." },
    .{ .name = "fade", .display_name = "Cross-fade", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds to cross-fade when Clip changes while playing, from and to nothing too (0 cuts at once)." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .omit_default = true, .tooltip = "Whether the layer's Time advances while the scene plays." },
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = -1.0e6, .max = 1.0e6, .speed = 0.1, .omit_default = true, .tooltip = "Seconds into the clip. A new clip starts from 0 unless Time is set with it." },
    .{ .name = "root_motion", .display_name = "Root Motion", .field_type = .bool, .omit_default = true, .tooltip = "This clip's own travel moves the entity too, by the layer's weight (Animator.root_motion is the base clip's)." },
    .{ .name = "from_clip", .display_name = "Fading Out", .field_type = .string, .len_field = "from_clip_len", .omit_default = true, .tooltip = "What the running cross-fade is leaving. Set by the engine." },
    .{ .name = "from_time", .display_name = "Fading Time", .field_type = .float, .min = -1.0e6, .max = 1.0e6, .speed = 0.1, .omit_default = true, .tooltip = "Seconds into the clip fading out. Set by the engine." },
    .{ .name = "from_speed", .display_name = "Fading Speed", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "Speed of the clip fading out. Set by the engine." },
    .{ .name = "from_loop", .display_name = "Fading Loop", .field_type = .bool, .omit_default = true, .tooltip = "Whether the clip fading out loops. Set by the engine." },
    .{ .name = "fade_left", .display_name = "Fade Left", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .omit_default = true, .tooltip = "Seconds left of the running cross-fade (0: none). Set by the engine." },
    .{ .name = "once", .display_name = "Plays Once", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Play Clip once, whatever Loop says, then go back to Goes Back To." },
    .{ .name = "back_to", .display_name = "Goes Back To", .field_type = .string, .len_field = "back_to_len", .omit_default = true, .since = "1.1.0", .tooltip = "Plays Once: what the layer plays when Clip ends. The engine fills it in when a cue or a script plays a clip once." },
    .{ .name = "back_time", .display_name = "Back Time", .field_type = .float, .min = -1.0e6, .max = 1.0e6, .speed = 0.1, .omit_default = true, .since = "1.1.0", .tooltip = "Plays Once: where in Goes Back To it goes on, in seconds." },
};

pub const AnimationLayers = struct {
    /// The layers, the first one lowest.
    layers: [max_layers]Layer = @splat(.{}),
    layer_count: u8 = 0,

    /// The layers in use, as authored.
    pub fn list(self: *const AnimationLayers) []const Layer {
        return self.layers[0..@min(self.layer_count, max_layers)];
    }

    /// The same, to change.
    pub fn listMut(self: *AnimationLayers) []Layer {
        return self.layers[0..@min(self.layer_count, max_layers)];
    }

    /// The layer called `name`, the first one listed; null when none is.
    pub fn find(self: *AnimationLayers, name: []const u8) ?*Layer {
        for (self.listMut()) |*layer| {
            if (std.mem.eql(u8, layer.getName(), name)) return layer;
        }
        return null;
    }

    /// Append a layer (null past `max_layers`) — for code and tests.
    pub fn add(self: *AnimationLayers, name: []const u8, clip: []const u8) ?*Layer {
        if (self.layer_count >= max_layers) return null;
        const layer = &self.layers[self.layer_count];
        layer.* = .{};
        layer.setName(name);
        layer.setClip(clip);
        self.layer_count += 1;
        return layer;
    }
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "layers",
        .display_name = "Layers",
        .row_name = "Layer",
        .count_field = "layer_count",
        .fields = &layer_fields,
        .tooltip = "The clips or trees over the Animator's, the first one lowest: up to 8.",
    },
};

pub const meta = component_meta.describeWithRows(AnimationLayers, .{
    .name = "AnimationLayers",
    .category = "Animation",
    .description = "Plays more clips or blend trees over the Animator's, each with a weight, its own bones, override or additive: arms that swing while the legs walk.",
}, &.{}, &rows);

/// What `bones` says, one name at a time: the name, and whether it takes the
/// bone (and all under it) in or leaves it out.
pub const BoneNames = struct {
    parts: std.mem.SplitIterator(u8, .scalar),

    pub const Named = struct { name: []const u8, leave_out: bool };

    pub fn init(text: []const u8) BoneNames {
        return .{ .parts = std.mem.splitScalar(u8, text, ',') };
    }

    pub fn next(self: *BoneNames) ?Named {
        while (self.parts.next()) |part| {
            var name = std.mem.trim(u8, part, " \t\r\n");
            const leave_out = name.len > 0 and name[0] == '-';
            if (leave_out) name = std.mem.trim(u8, name[1..], " \t\r\n");
            if (name.len > 0) return .{ .name = name, .leave_out = leave_out };
        }
        return null;
    }
};

test {
    _ = @import("animation_layers_tests.zig");
}
