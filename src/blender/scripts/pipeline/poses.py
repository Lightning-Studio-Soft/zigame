# Stage: key poses. Two looping clips written as actions — an idle (breathing,
# a slow sway) and a walk (legs and arms swinging in opposition, the hips
# bobbing, and the ROOT moving forward one stride a cycle, so a planted foot
# stands still in the world: the engine's root motion carries the character)
# — each keyed so its last pose is its first, so the loop seam is zero by
# construction. The idle is smooth; the walk's swing is linear, which is what
# keeps a planted foot's speed constant against the root's. A fighter's
# poses would be stepped ("CONSTANT").
#
# params:
#   object: string = "" -- the armature to animate; empty takes the first armature
#   fps: integer(1..240) = 30 -- frames per second
#   idle_frames: integer(>0) = 48 -- the idle loop's length (frames)
#   walk_frames: integer(>0) = 24 -- the walk loop's length (frames)
#   interpolation: "BEZIER" | "LINEAR" | "CONSTANT" | "SINE" | "QUAD" | "CUBIC" | "QUART" | "QUINT" | "EXPO" | "CIRC" | "BACK" | "BOUNCE" | "ELASTIC" = "BEZIER" -- the idle's
#       keyframe interpolation
#   walk_interpolation: "BEZIER" | "LINEAR" | "CONSTANT" | "SINE" | "QUAD" | "CUBIC" | "QUART" | "QUINT" | "EXPO" | "CIRC" | "BACK" | "BOUNCE" | "ELASTIC" = "LINEAR" -- the walk's
#       keyframe interpolation
#   walk_in_place: boolean = false -- true keeps the root still instead of moving a stride a cycle
#   swing_degrees: number = 28 -- how far the legs and arms swing in the walk (degrees)
#
import math

import bpy
from mathutils import Euler, Vector

lib = zigame.lib
p = zigame.params
fps = int(p.get("fps", 30))
idle_frames = int(p.get("idle_frames", 48))
walk_frames = int(p.get("walk_frames", 24))
interpolation = p.get("interpolation", "BEZIER")
walk_interpolation = p.get("walk_interpolation", "LINEAR")
walk_in_place = bool(p.get("walk_in_place", False))
swing_degrees = float(p.get("swing_degrees", 28.0))

lib.ensure_object_mode()
rig = lib.find_armature(p.get("object", ""))
scene = bpy.context.scene
scene.render.fps = fps
scene.render.fps_base = 1.0
if rig.animation_data is None:
    rig.animation_data_create()
lib.set_active(rig)


def pose_bone(*names):
    for name in names:
        found = rig.pose.bones.get(name)
        if found is not None:
            return found
    return None


def new_action(name):
    old = bpy.data.actions.get(name)
    if old is not None:
        bpy.data.actions.remove(old)
    action = bpy.data.actions.new(name)
    action.use_fake_user = True
    # Blender 4.4+ slotted actions: keying through the pose bones makes the
    # slot, which `lib.assign_action` then binds; older Blenders have no slots.
    lib.assign_action(rig, action)
    return action


def key(bone, frame, rotation=None, location=None):
    if bone is None:
        return
    bone.rotation_mode = "XYZ"
    if rotation is not None:
        bone.rotation_euler = Euler([math.radians(v) for v in rotation], "XYZ")
        bone.keyframe_insert(data_path="rotation_euler", frame=frame)
    if location is not None:
        bone.location = location
        bone.keyframe_insert(data_path="location", frame=frame)


def set_interpolation(action, mode):
    lib.assign_action(rig, action)
    for fcurve in lib.action_fcurves(action):
        for point in fcurve.keyframe_points:
            point.interpolation = mode
        fcurve.update()


def rest_all(frame):
    for bone in rig.pose.bones:
        key(bone, frame, rotation=(0, 0, 0), location=(0, 0, 0))


def local_offset(bone, world_delta):
    """A pose bone's `location` is in its rest space: turn a world move into it."""
    return bone.bone.matrix_local.to_3x3().inverted() @ Vector(world_delta)




# --- idle: breathe and sway, 4 keys, first == last ---
idle = new_action("idle")
quarter = idle_frames / 4.0
for step in range(5):
    frame = int(round(step * quarter))
    phase = math.sin(step * math.pi / 2.0)
    rest_all(frame)
    key(pose_bone("chest"), frame, rotation=(2.0 * phase, 0, 0))
    key(pose_bone("spine"), frame, rotation=(1.0 * phase, 0, 0.8 * phase))
    key(pose_bone("head"), frame, rotation=(-1.5 * phase, 0, 0))
    key(pose_bone("hips"), frame, location=(0, 0, 0.004 * phase))
    key(pose_bone("upper_arm.L"), frame, rotation=(0, 0, -2.0 * phase))
    key(pose_bone("upper_arm.R"), frame, rotation=(0, 0, 2.0 * phase))
set_interpolation(idle, interpolation)
lib.set_action_frame_range(idle, 0, idle_frames)

# --- walk: legs and arms in opposition, the hips bobbing twice a cycle and
# --- carrying the body forward (-Y, Blender's front) ---
walk = new_action("walk")
hips = pose_bone("hips")
for step in range(5):
    frame = int(round(step * walk_frames / 4.0))
    swing = math.cos(step * math.pi / 2.0)          # +1, 0, -1, 0, +1
    lift = max(math.sin(step * math.pi / 2.0), 0.0)  # the leg coming forward bends
    lift_back = max(-math.sin(step * math.pi / 2.0), 0.0)
    rest_all(frame)
    key(pose_bone("thigh.L"), frame, rotation=(-swing_degrees * swing, 0, 0))
    key(pose_bone("thigh.R"), frame, rotation=(swing_degrees * swing, 0, 0))
    key(pose_bone("shin.L"), frame, rotation=(40.0 * lift_back, 0, 0))
    key(pose_bone("shin.R"), frame, rotation=(40.0 * lift, 0, 0))
    key(pose_bone("upper_arm.L"), frame, rotation=(24.0 * swing, 0, 0))
    key(pose_bone("upper_arm.R"), frame, rotation=(-24.0 * swing, 0, 0))
    key(pose_bone("forearm.L"), frame, rotation=(-12.0 + 8.0 * swing, 0, 0))
    key(pose_bone("forearm.R"), frame, rotation=(-12.0 - 8.0 * swing, 0, 0))
    key(pose_bone("spine"), frame, rotation=(0, 0, 4.0 * swing))
set_interpolation(walk, walk_interpolation)

# The root follows the PLANTED foot: with the legs keyed (and the hips still
# at rest), read both feet in world space at every frame and move the hips
# each frame by exactly what the planted foot would otherwise slide — a foot
# on the ground then stands still in the world whatever the swing's curve
# (a constant root speed left the feet sliding 0.066 m/s on the 5.2.2 live
# drive: a foot travels an arc, not a line). The planted foot is the one
# moving BACKWARD under the body that frame (the swinging one moves
# forward); by height the two feet are within a centimetre near the
# crossing and the rule flipped to the swinging leg, walking the root back.
# `walk_in_place` skips it.
cycle_distance = 0.0
feet = [pose_bone("foot.L"), pose_bone("foot.R")]
if hips is not None and all(foot is not None for foot in feet) and not walk_in_place:
    lib.assign_action(rig, walk)
    positions = []
    for frame in range(0, walk_frames + 1):
        scene.frame_set(frame)
        bpy.context.view_layer.update()
        positions.append([(rig.matrix_world @ foot.head).copy() for foot in feet])
    forward = Vector((0.0, -1.0, 0.0))  # the toes point -Y (base_mesh)
    offset = Vector((0.0, 0.0, 0.0))
    for frame in range(0, walk_frames + 1):
        if frame > 0:
            previous, current = positions[frame - 1], positions[frame]
            deltas = [current[index] - previous[index] for index in range(2)]
            planted = 0 if deltas[0].dot(forward) <= deltas[1].dot(forward) else 1
            slide = deltas[planted]
            slide.z = 0.0
            offset -= slide
        bob = abs(math.cos(2.0 * math.pi * frame / walk_frames))
        key(hips, frame, location=local_offset(hips, (offset.x, offset.y, -0.012 * (1.0 - bob))))
    cycle_distance = offset.length
    set_interpolation(walk, walk_interpolation)
    scene.frame_set(0)
lib.set_action_frame_range(walk, 0, walk_frames)

lib.assign_action(rig, idle)
scene.frame_start = 0
scene.frame_end = idle_frames
scene.frame_set(0)
zigame.result({
    "ok": True,
    "armature": rig.name,
    "fps": fps,
    "clips": [{"name": "idle", "frames": idle_frames}, {"name": "walk", "frames": walk_frames, "root_motion": round(cycle_distance, 4)}],
})
