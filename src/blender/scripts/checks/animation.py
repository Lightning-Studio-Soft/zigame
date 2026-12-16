# art_check_animation: do the clips loop, and do the feet slide? Per action:
# frames and seconds, the loop seam (the pose at the first frame against the
# last), foot sliding while a foot is planted, and the root's motion.
#
# params: {"object": "", "loop_tolerance": 0.02, "slide_tolerance": 0.03}
import math

import bpy
from mathutils import Vector

lib = zigame.lib
params = zigame.params
loop_tolerance = float(params.get("loop_tolerance", 0.02))
slide_tolerance = float(params.get("slide_tolerance", 0.03))

lib.ensure_object_mode()
# A prop made without a rig on purpose answers green (nothing to check).
lib.answer_static_prop(zigame, "animation", params.get("object", ""))
armature = lib.find_armature(params.get("object", ""))
if armature.animation_data is None:
    armature.animation_data_create()
scene = bpy.context.scene
fps = scene.render.fps / scene.render.fps_base
original_action = armature.animation_data.action
original_frame = scene.frame_current

ROOT_NAMES = ("hips", "root", "pelvis", "Hips", "Root")


def pose_bones(names):
    return [armature.pose.bones[name] for name in names if name in armature.pose.bones]


# Every bone whose name starts with "foot" is a foot: a humanoid's foot.L and
# foot.R, a creature's foot1.L ... foot3.R (the swarmling's six claws).
feet = [bone for bone in armature.pose.bones if bone.name.lower().startswith("foot")]
root = next(iter(pose_bones(ROOT_NAMES)), None)


def sample(frame):
    scene.frame_set(int(frame))
    bpy.context.view_layer.update()
    heads = {bone.name: (armature.matrix_world @ bone.head).copy() for bone in armature.pose.bones}
    rotations = {bone.name: bone.matrix_basis.to_quaternion() for bone in armature.pose.bones}
    return heads, rotations


clips = []
findings = []
for action in bpy.data.actions:
    if not any(fc.data_path.startswith("pose.bones") for fc in lib.action_fcurves(action)):
        continue
    lib.assign_action(armature, action)
    first, last = lib.action_frame_range(action)
    frames = int(round(last - first))
    if frames <= 0:
        continue
    heads_first, rot_first = sample(first)
    heads_last, rot_last = sample(last)
    # The seam: the largest angle any bone turns between the last frame and
    # the first (a loop should end where it began).
    seam = 0.0
    for name, quaternion in rot_first.items():
        other = rot_last.get(name)
        if other is None:
            continue
        seam = max(seam, quaternion.rotation_difference(other).angle)
    # Foot sliding: over the clip, a foot within 2 cm of its lowest height is
    # "planted". A planted foot should stand still IN THE WORLD, so its mean
    # horizontal speed while planted is the slide — when the clip moves its
    # root (root motion, which the engine applies to the entity). A clip that
    # stays in place cannot plant a foot at all: its planted feet run backward
    # at the speed the game must move the character, reported as
    # `treadmill_speed` for the game to match, and never a slide.
    step = 1
    samples = []
    for frame in range(int(first), int(last) + 1, step):
        heads, _ = sample(frame)
        samples.append((frame, heads))
    planted_speed = 0.0
    root_motion = 0.0
    if root is not None and len(samples) > 1:
        delta = samples[-1][1][root.name] - samples[0][1][root.name]
        delta.z = 0.0
        root_motion = delta.length
    if feet and len(samples) > 1:
        lowest = {foot.name: min(h[foot.name].z for _, h in samples) for foot in feet}
        speeds = []
        for (frame_a, heads_a), (frame_b, heads_b) in zip(samples, samples[1:]):
            for foot in feet:
                if heads_a[foot.name].z - lowest[foot.name] > 0.02 or heads_b[foot.name].z - lowest[foot.name] > 0.02:
                    continue
                move = heads_b[foot.name] - heads_a[foot.name]
                move.z = 0.0
                speeds.append(move.length * fps / max(frame_b - frame_a, 1))
        if speeds:
            planted_speed = sum(speeds) / len(speeds)
    in_place = root_motion < 0.01
    slide = 0.0 if in_place else planted_speed
    treadmill = planted_speed if in_place else 0.0
    clip = {
        "name": action.name,
        "frames": frames,
        "seconds": round(frames / fps, 4),
        "loop_seam_error": round(seam, 5),
        "foot_slide": round(slide, 5),
        "root_motion": round(root_motion, 5),
        "treadmill_speed": round(treadmill, 5),
    }
    clips.append(clip)
    if seam > loop_tolerance:
        findings.append({"severity": "warn", "message": "%s: the last frame is %.3f rad from the first (loop seam; tolerance %.3f)" % (action.name, seam, loop_tolerance)})
    if slide > slide_tolerance:
        findings.append({"severity": "warn", "message": "%s: planted feet slide %.3f m/s against the root's motion (tolerance %.3f)" % (action.name, slide, slide_tolerance)})
    if in_place and treadmill > slide_tolerance:
        findings.append({"severity": "info", "message": "%s stays in place: move the character at about %.2f m/s to match its feet" % (action.name, treadmill)})

lib.assign_action(armature, original_action)
scene.frame_set(original_frame)
if not clips:
    findings.append({"severity": "err", "message": "no action animates %s" % armature.name})

ok = not any(finding["severity"] == "err" for finding in findings)
zigame.result({
    "ok": ok,
    "armature": armature.name,
    "fps": fps,
    "clips": clips,
    "feet": [bone.name for bone in feet],
    "tolerance": {"loop_seam": loop_tolerance, "foot_slide": slide_tolerance},
    "findings": findings,
})
