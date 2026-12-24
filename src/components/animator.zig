//! Animator — plays a glTF skinned-animation clip on a skinned `MeshRenderer`
//! (docs/RENDERING.md → "Animation"). Data only: the parsed skeleton and the
//! joint matrices it produces each frame live on the GPU side
//! (`gpu/world_renderer.zig`), keyed by reading this component straight off
//! the entity — the same side-table split `AudioSource`/`RigidBody` use, one
//! step further, since here even the *simulation* half (`animation.system.tick`)
//! is nothing but this struct's own fields.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// The most `Animator.time` holds in a file and over the network.
pub const max_time: f32 = 3600;

pub const Animator = struct {
    /// Clip name, matched against the glTF file's `animations[].name`
    /// (`gltf.Model.findAnimation`). Empty plays nothing.
    clip: [64]u8 = @splat(0),
    clip_len: u8 = 0,
    /// Playback speed multiplier: 2 plays twice as fast, negative reverses.
    speed: f32 = 1.0,
    /// Whether `animation.system.tick` advances `time` this frame.
    playing: bool = true,
    /// Restart at the clip's duration instead of holding the last pose.
    loop: bool = true,
    /// Seconds into the clip. Advanced by `animation.system.tick`; wrapped or
    /// clamped to the clip's own duration at sampling time (the component
    /// itself does not know the duration — that lives in the glTF file).
    /// Serialized, so a saved game resumes mid-animation.
    time: f32 = 0,
    /// Seconds to cross-fade when `clip` changes while playing: the old clip
    /// keeps running and fades out as the new one fades in. 0 cuts at once
    /// (the behaviour from before cross-fades existed).
    fade: f32 = 0,
    /// The clip's own horizontal travel (its root joint walking forward)
    /// moves the ENTITY — its `Transform`, or its `CharacterBody` when it has
    /// one — and the mesh stays on the entity. Off (the default), the mesh
    /// walks away from the entity and snaps back each cycle, as a file plays.
    root_motion: bool = false,
    /// Stepped animation (docs/RENDERING.md → "Presentation"): the pose is
    /// sampled at whole steps of this many frames per second, so a clip
    /// plays "on twos" at 12 (of a 24 fps animation) or "on threes" at 8 —
    /// the clip's own time still advances smoothly. 0 = every frame smooth.
    step_fps: f32 = 0,

    /// Runtime only (never serialised): the clip and time `animation.tick`
    /// saw at the end of the last tick — how a change of `clip` is noticed,
    /// and what the fade starts from.
    seen_clip: [64]u8 = @splat(0),
    seen_clip_len: u8 = 0,
    seen_time: f32 = 0,
    seen_loop: bool = true,
    seen_speed: f32 = 1.0,
    /// Runtime only: the clip fading out, its own time/loop/speed, and how far
    /// the fade has come in seconds. `from_clip_len == 0` means no fade is running.
    from_clip: [64]u8 = @splat(0),
    from_clip_len: u8 = 0,
    from_time: f32 = 0,
    from_loop: bool = true,
    from_speed: f32 = 1.0,
    fade_elapsed: f32 = 0,
    /// Runtime only: seconds the running fade takes, or the one the next change
    /// of `clip` starts, when whoever asked for it has a length of its own (a
    /// clip of a time line, docs/STORY.md). 0 is the character's own `fade`.
    fade_over: f32 = 0,
    /// Runtime only: true once a non-looping clip has reached its end.
    finished: bool = false,
    /// Runtime only: how long a looping clip is, known once `time` has left
    /// what the field may hold (`keptTime`). 0 is not known.
    cycle: f32 = 0,

    /// Set the clip name (truncated at 63 bytes, NUL-terminated).
    pub fn setClip(self: *Animator, name: []const u8) void {
        const copy_len = @min(name.len, self.clip.len - 1);
        @memcpy(self.clip[0..copy_len], name[0..copy_len]);
        self.clip[copy_len] = 0;
        self.clip_len = @intCast(copy_len);
    }

    /// The clip name, without the NUL.
    pub fn getClip(self: *const Animator) []const u8 {
        return self.clip[0..self.clip_len];
    }

    /// The clip fading out, or "" when no cross-fade is running.
    pub fn getFromClip(self: *const Animator) []const u8 {
        return self.from_clip[0..self.from_clip_len];
    }

    /// Seconds the running cross-fade takes, or one that starts now.
    pub fn fadeSeconds(self: *const Animator) f32 {
        return if (self.fade_over > 0) self.fade_over else self.fade;
    }

    /// **`time` inside the field's range, at the same moment of the clip.** The
    /// clock of a looping clip runs on for ever, and falls below 0 when the clip
    /// plays backwards; the network has no number for either.
    pub fn keptTime(self: *const Animator) f32 {
        if (self.time >= 0 and self.time <= max_time) return self.time;
        if (!self.loop or !std.math.isFinite(self.time)) return if (self.time > max_time) max_time else 0;
        // As many whole turns as the range holds, so the clock starts again
        // once an hour and not at every turn.
        const cycle: f64 = self.cycle;
        const turns = if (cycle > 0) @floor(max_time / cycle) else 0;
        return @floatCast(@mod(@as(f64, self.time), if (turns >= 1) turns * cycle else max_time));
    }

    /// How far the running cross-fade has come, 0 (all the old clip) to 1
    /// (all the new one); 1 when none is running.
    pub fn fadeWeight(self: *const Animator) f32 {
        const seconds = self.fadeSeconds();
        if (self.from_clip_len == 0 or !(seconds > 0)) return 1;
        return std.math.clamp(self.fade_elapsed / seconds, 0, 1);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "Animation clip name, matched against the glTF file's animations (e.g. Walk). Empty plays nothing." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .tooltip = "Playback speed multiplier: 2 is twice as fast, negative plays backwards." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .tooltip = "Whether Time advances while the scene plays." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .bool, .tooltip = "Restart at the clip's duration instead of holding the last pose." },
    .{ .name = "time", .display_name = "Time", .field_type = .float, .min = 0.0, .max = max_time, .speed = 0.1, .tooltip = "Seconds into the clip. Advances automatically while Playing; scrub it by hand while stopped." },
    .{ .name = "fade", .display_name = "Cross-fade", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds to cross-fade when Clip changes while playing (0 cuts at once)." },
    .{ .name = "root_motion", .display_name = "Root Motion", .field_type = .bool, .tooltip = "The clip's own travel moves the entity (or its CharacterBody) instead of walking the mesh away from it." },
    .{ .name = "step_fps", .display_name = "Step FPS", .field_type = .float, .min = 0.0, .max = 120.0, .speed = 1.0, .tooltip = "Stepped animation: sample the pose at this many steps per second (12 = on twos at 24 fps). 0 = smooth." },
};

pub const meta = component_meta.describe(Animator, .{
    .name = "Animator",
    .category = "Animation",
    .description = "Plays a named glTF animation clip on a skinned mesh.",
    .also = "animate animation walk run",
}, &fields);
