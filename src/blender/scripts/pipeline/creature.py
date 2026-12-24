# Stage: creature. A stylised creature or character made to a bar, from a
# description (docs/ASSETS.md -> "Made to a bar"): a fox, a cat, a chibi
# fox kid. The body is sculpted the way lib.py's shape kit sculpts --
# overlapping parts fused into ONE smooth surface, exactly symmetric -- then
# coloured by regions with clean borders, given a face (eyes with a glint, a
# nose) as pieces on its surface, mapped, rigged, weighted and animated with
# clips solved on every frame (legs by two-bone IK onto where each paw
# stands). The clips stay in place: the game moves the character.
#
# params:
#   preset: "fox" | "cat" | "kit" = "fox" -- a description to start from
#   kind: "quadruped" | "biped" = fox quadruped, cat quadruped, kit biped -- the body plan; not the preset's own
#       asks for the shape keys the preset lacks
#   name: string = fox Fox, cat Cat, kit Kit -- the object's name in the file
#   scale: number(>0) = 1.0 -- metres per unit of the description
#   shape: object -- proportions laid over the preset's, key by key (metres at scale 1)
#   shape.head_radius: number(>0) = fox 0.115, cat 0.12, kit 0.15 -- the head
#   shape.head_length: number(>0) = fox 1.0, cat 0.95, kit 0.95 -- front to back, a share of head_radius
#   shape.snout_length: number(0..) = fox 0.12, cat 0.035, kit 0.085 -- the muzzle
#   shape.snout_radius: number(>0) = fox 0.055, cat 0.05, kit 0.058 -- its thickness
#   shape.snout_drop: number = fox 0.025, cat 0.03, kit 0.02 -- how far its tip hangs
#   shape.nose_radius: number(>0) = fox 0.02, cat 0.014, kit 0.022 -- the nose
#   shape.cheek_tuft: number(0..) = fox 0.06, cat 0.03, kit 0.06 -- cheek fur, 0 for none
#   shape.ear_length: number(>0) = fox 0.19, cat 0.1, kit 0.2 -- the ears
#   shape.ear_width: number(>0) = fox 0.052, cat 0.052, kit 0.06 -- at the base
#   shape.ear_spread: number(0..) = fox 0.055, cat 0.07, kit 0.075 -- from the middle
#   shape.ear_flat: number(>0) = fox 0.42, cat 0.45, kit 0.42 -- how thick, a share of ear_width
#   shape.ear_splay: number = fox 0.28, cat 0.35, kit 0.3 -- lean out, per unit up
#   shape.eye_width: number(>0) = fox 0.027, cat 0.031, kit 0.034 -- the eyes
#   shape.eye_height: number(>0) = fox 0.037, cat 0.036, kit 0.047 -- the eyes
#   shape.eye_yaw: number(-90..90) = fox 30, cat 27, kit 27 -- how far apart, degrees
#   shape.eye_pitch: number(-90..90) = fox 11, cat 8, kit 9 -- how high, degrees
#   shape.eye_tilt: number(-180..180) = fox 8, cat 6, kit 7 -- their slant, degrees
#   shape.neck_length: number(0..) = fox 0.09, cat 0.07, kit 0.035 -- the neck
#   shape.chest_radius: number(>0) = fox 0.104, cat 0.095, kit 0.074 -- the chest
#   shape.leg_radius: number(>0) = fox 0.033, cat 0.031, kit 0.036 -- the legs
#   shape.tail_length: number(>0) = fox 0.42, cat 0.42, kit 0.38 -- the tail
#   shape.tail_radius: number(>0) = fox 0.095, cat 0.032, kit 0.09 -- its thickest
#   shape.tail_lift: number = fox 0.32, cat 0.45, kit 0.5 -- carried how high, a share of its length
#   shape.tail_brush: number(0..) = 0.05 -- a tail thicker than this is a brush
#   shape.body_length: number(>0) = fox 0.2, cat 0.22 -- chest to hips
#   shape.body_height: number(>0) = fox 0.235, cat 0.225 -- ground to mid body
#   shape.hip_radius: number(>0) = fox 0.094, cat 0.092 -- the hips
#   shape.head_height: number(>0) = fox 0.42, cat 0.4 -- ground to mid head
#   shape.chest_tuft: number(0..) = fox 0.05, cat 0.0 -- chest fur, 0 for none
#   shape.paw_radius: number(>0) = fox 0.036, cat 0.035 -- the paws
#   shape.leg_spread: number(0..) = fox 0.058, cat 0.056 -- from the middle
#   shape.leg_length: number(>0) = kit 0.15 -- hip to ankle
#   shape.hip_width: number(0..) = kit 0.05 -- from the middle to a leg
#   shape.pelvis_radius: number(>0) = kit 0.085 -- the hips
#   shape.torso_length: number(>0) = kit 0.13 -- hips to chest
#   shape.foot_radius: number(>0) = kit 0.034 -- the feet
#   shape.foot_length: number(>0) = kit 0.055 -- half a foot
#   shape.shoulder_width: number(0..) = kit 0.07 -- from the middle to an arm
#   shape.arm_length: number(>0) = kit 0.15 -- shoulder to wrist
#   shape.arm_radius: number(>0) = kit 0.025 -- the arms
#   shape.hand_radius: number(>0) = kit 0.03 -- the hands
#   palette: object{fur, white, dark, inner, eye, glint, nose, scarf, iris} of colour -- colours laid over the
#       preset's (iris: the ring anime_eyes draws)
#   features: object -- what it wears, laid over the preset's
#   features.scarf: boolean = true -- round its neck
#   features.scarf_size: number(>0) = 0.022 -- its thickness
#   features.scarf_at: number(0..1) = 0.38 -- 0 at the chest, 1 at the head
#   features.tail_tip: boolean = fox true, cat false, kit true -- light
#   features.socks: boolean = true -- dark feet
#   features.mask: boolean = true -- a light muzzle and cheeks
#   features.ear_tips: boolean = fox true, cat false, kit true -- dark
#   features.anime_eyes: boolean = false -- bigger, with an iris, a pupil and two highlights
#   triangle_budget: integer(>0) = 12000 -- the most triangles to keep
#   face_budget: integer(0..) -- kept back for the face; default 1500, 3200 with anime_eyes
#   voxel: number(>0) = 0.005 -- the remesh's voxel, at scale 1
#   blend: number(0..) = 2.0 -- how softly the parts fuse, in voxels
#   clips: array of "idle" | "walk" | "run" | "jump" = ["idle", "run", "jump"] -- the clips to make
#   fps: integer(1..240) = 30 -- the clips' frame rate
#   rig_name: string -- the armature's name; default the creature's name plus "Rig"
#
import math
import os

import bpy
from mathutils import Matrix, Vector

lib = zigame.lib
np = lib.np
p = zigame.params


# --- descriptions -----------------------------------------------------------
#
# A preset is a starting point; `shape`, `palette` and `features` lay the
# caller's words over it, key by key. Lengths are in units of the description
# (metres at scale 1); `head_length`, `ear_flat`, `tail_lift` are ratios and
# `eye_*` angles are degrees.

FOX_FACE = {
    "head_length": 1.0, "snout_length": 0.12, "snout_radius": 0.055, "snout_drop": 0.025,
    "ear_length": 0.19, "ear_width": 0.052, "ear_spread": 0.055, "ear_flat": 0.42, "ear_splay": 0.28,
    "cheek_tuft": 0.06, "eye_width": 0.027, "eye_height": 0.037, "eye_yaw": 30.0, "eye_pitch": 11.0,
    "eye_tilt": 8.0, "nose_radius": 0.02,
}
FOX_PALETTE = {"fur": "#f2782c", "white": "#fff4e6", "dark": "#3b2722", "inner": "#ffd3bd",
               "eye": "#1e1512", "glint": "#ffffff", "nose": "#1e1512", "scarf": "#2fa3dd", "iris": "#2fb89e"}

PRESETS = {
    "fox": {
        "kind": "quadruped",
        "name": "Fox",
        "shape": dict(FOX_FACE, **{
            "body_length": 0.2, "chest_radius": 0.104, "hip_radius": 0.094, "body_height": 0.235,
            "neck_length": 0.09, "head_radius": 0.115, "head_height": 0.42, "chest_tuft": 0.05,
            "leg_radius": 0.033, "paw_radius": 0.036, "leg_spread": 0.058,
            "tail_length": 0.42, "tail_radius": 0.095, "tail_lift": 0.32,
        }),
        "palette": dict(FOX_PALETTE),
        "features": {"scarf": True, "tail_tip": True, "socks": True, "mask": True, "ear_tips": True},
    },
    "cat": {
        "kind": "quadruped",
        "name": "Cat",
        "shape": dict(FOX_FACE, **{
            "body_length": 0.22, "chest_radius": 0.095, "hip_radius": 0.092, "body_height": 0.225,
            "neck_length": 0.07, "head_radius": 0.12, "head_height": 0.4, "head_length": 0.95, "chest_tuft": 0.0,
            "snout_length": 0.035, "snout_radius": 0.05, "snout_drop": 0.03,
            "ear_length": 0.1, "ear_width": 0.052, "ear_spread": 0.07, "ear_flat": 0.45, "ear_splay": 0.35,
            "cheek_tuft": 0.03, "eye_width": 0.031, "eye_height": 0.036, "eye_yaw": 27.0, "eye_pitch": 8.0,
            "eye_tilt": 6.0, "nose_radius": 0.014,
            "leg_radius": 0.031, "paw_radius": 0.035, "leg_spread": 0.056,
            "tail_length": 0.42, "tail_radius": 0.032, "tail_lift": 0.45,
        }),
        "palette": {"fur": "#8b90a0", "white": "#f4f1ec", "dark": "#4a4e5a", "inner": "#f3b9b9",
                    "eye": "#1b2a1e", "glint": "#ffffff", "nose": "#e58a9a", "scarf": "#e2464f", "iris": "#7fbf3f"},
        "features": {"scarf": True, "tail_tip": False, "socks": True, "mask": True, "ear_tips": False},
    },
    "kit": {
        "kind": "biped",
        "name": "Kit",
        "shape": dict(FOX_FACE, **{
            "leg_length": 0.15, "hip_width": 0.05, "pelvis_radius": 0.085, "chest_radius": 0.074,
            "torso_length": 0.13, "leg_radius": 0.036, "foot_radius": 0.034, "foot_length": 0.055,
            "arm_length": 0.15, "arm_radius": 0.025, "hand_radius": 0.03, "shoulder_width": 0.07,
            "neck_length": 0.035, "head_radius": 0.15, "head_length": 0.95,
            "snout_length": 0.085, "snout_radius": 0.058, "snout_drop": 0.02,
            "ear_length": 0.2, "ear_width": 0.06, "ear_spread": 0.075, "ear_splay": 0.3,
            "cheek_tuft": 0.06, "eye_width": 0.034, "eye_height": 0.047, "eye_yaw": 27.0, "eye_pitch": 9.0,
            "eye_tilt": 7.0, "nose_radius": 0.022,
            "tail_length": 0.38, "tail_radius": 0.09, "tail_lift": 0.5,
        }),
        "palette": dict(FOX_PALETTE),
        "features": {"scarf": True, "tail_tip": True, "socks": True, "mask": True, "ear_tips": True},
    },
}
CLIPS = ("idle", "walk", "run", "jump")


def merged(preset_name):
    base = PRESETS.get(preset_name)
    if base is None:
        raise lib.Refused("no creature preset %r (known: %s)" % (preset_name, ", ".join(sorted(PRESETS))))
    out = {"kind": p.get("kind", base["kind"]), "name": p.get("name", base["name"])}
    for key in ("shape", "palette", "features"):
        table = dict(base[key])
        table.update(p.get(key) or {})
        out[key] = table
    return out


description = merged(p.get("preset", "fox"))
kind = description["kind"]
if kind not in ("quadruped", "biped"):
    raise lib.Refused("creature kind %r: give quadruped or biped" % kind)
missing = sorted({key for base in PRESETS.values() if base["kind"] == kind for key in base["shape"]} - set(description["shape"]))
if missing:
    raise lib.Refused("a %s needs these of its shape too: %s" % (kind, ", ".join(missing)))
unit = float(p.get("scale", 1.0))
RATIOS = ("head_length", "ear_flat", "ear_splay", "tail_lift", "eye_yaw", "eye_pitch", "eye_tilt")
shape = {key: (float(value) if key in RATIOS else float(value) * unit) for key, value in description["shape"].items()}
features = description["features"]
palette = lib.palette_of(description["palette"], None)
name = description["name"]
voxel = float(p.get("voxel", 0.005)) * unit
budget = int(p.get("triangle_budget", 12000))
fps = int(p.get("fps", 30))
clips = list(p.get("clips") or ["idle", "run", "jump"])
for clip in clips:
    if clip not in CLIPS:
        raise lib.Refused("no clip %r (known: %s)" % (clip, ", ".join(CLIPS)))


def mirror(point):
    return Vector((-point[0], point[1], point[2]))


def paired(maker, side_name):
    """Both sides of a part made on +X: [left, right]."""
    return [maker(1.0, side_name + ".L"), maker(-1.0, side_name + ".R")]


# --- the head, the tail, the scarf: every kind's ---------------------------

def head_parts(s, centre):
    """The head with its muzzle, cheek tufts and ears around `centre`."""
    head = s["head_radius"]
    centre = Vector(centre)
    parts = [lib.Ellipsoid("head", tuple(centre), (head * 1.04, head * s["head_length"], head * 0.92), bone="head")]
    snout_base = centre + Vector((0, -head * 0.62, -head * 0.18))
    snout_tip = snout_base + Vector((0, -s["snout_length"], -s["snout_drop"]))
    parts.append(lib.Tube("snout", [tuple(snout_base + Vector((0, head * 0.35, 0.01 * unit))), tuple(snout_base),
                                    tuple(snout_base.lerp(snout_tip, 0.6)), tuple(snout_tip)],
                          [s["snout_radius"] * 1.25, s["snout_radius"], s["snout_radius"] * 0.68, s["snout_radius"] * 0.42],
                          flatten=0.82, thin=(0, 0, 1), bone="head", cap=0.8))
    if s["cheek_tuft"] > 0.0:
        def cheek(sign, part_name):
            tuft = s["cheek_tuft"]
            root = centre + Vector((sign * head * 0.5, -head * 0.05, -head * 0.42))
            middle = root + Vector((sign * tuft * 0.95, tuft * 0.55, -tuft * 0.3))
            tip = middle + Vector((sign * tuft * 0.6, tuft * 0.75, -tuft * 0.25))
            return lib.Tube(part_name, [tuple(root), tuple(middle), tuple(tip)], [tuft * 0.95, tuft * 0.6, tuft * 0.08],
                            flatten=0.55, thin=(0, 0, 1), bone="head", cap=0.4)
        parts += paired(cheek, "cheek")
    ears = {}

    def ear(sign, part_name):
        length = s["ear_length"]
        width = s["ear_width"]
        base = centre + Vector((sign * s["ear_spread"], head * 0.08, head * 0.62))
        out = Vector((sign * s["ear_splay"], 0.06, 1.0)).normalized()
        points = [base - out * width * 0.5, base + out * length * 0.3, base + out * length * 0.65, base + out * length]
        ears[part_name] = (tuple(base), tuple(base + out * length))
        return lib.Tube(part_name, [tuple(point) for point in points], [width * 1.05, width, width * 0.62, width * 0.12],
                        flatten=s["ear_flat"], thin=(0, 1, 0.12), bone=part_name, cap=0.3)
    parts += paired(ear, "ear")
    marks = {"head": tuple(centre), "head_radius": head, "snout_tip": tuple(snout_tip),
             "head_top": tuple(centre + Vector((0, 0, head * 0.9))), "ears": ears}
    return parts, marks


def tail_part(s, root, back=Vector((0, 1, 0))):
    """A fox's brush (or a cat's whip) from `root`, out along `back`, lifting."""
    length = s["tail_length"]
    radius = s["tail_radius"]
    lift = s["tail_lift"]
    root = Vector(root)
    points = []
    for step in range(6):
        t = step / 5.0
        points.append(root + back * (length * (0.62 * t + 0.1 * math.sin(t * math.pi))) + Vector((0, 0, length * lift * (t ** 1.4) * 1.4)))
    if radius > s.get("tail_brush", 0.05 * unit):
        radii = [radius * 0.3, radius * 0.8, radius * 1.0, radius * 0.92, radius * 0.55, radius * 0.04]
    else:
        radii = [radius * 1.1, radius, radius * 0.95, radius * 0.9, radius * 0.85, radius * 0.6]
    return lib.Tube("tail", [tuple(point) for point in points], radii, sides=18, bone="tail1", cap=0.5), [tuple(point) for point in points]


def scarf_parts(neck_start, neck_end, radius_start, radius_end):
    """A rolled scarf round the neck with a knot and a short hanging end:
    hard parts, so its edge against the fur stays crisp."""
    band = float(features.get("scarf_size", 0.022)) * unit
    along = float(features.get("scarf_at", 0.38))
    neck_start, neck_end = Vector(neck_start), Vector(neck_end)
    middle = neck_start.lerp(neck_end, along)
    axis = (neck_end - neck_start).normalized()
    front = Vector((0, -1, 0)) - axis * Vector((0, -1, 0)).dot(axis)
    front.normalize()
    side = axis.cross(front).normalized()
    radius = radius_start + (radius_end - radius_start) * along + band * 0.15
    ring = [middle + front * (math.cos(2.0 * math.pi * step / 16.0) * radius) + side * (math.sin(2.0 * math.pi * step / 16.0) * radius)
            for step in range(17)]
    scarf = lib.Tube("scarf", [tuple(point) for point in ring], [band] * len(ring), bone="chest", cap=0.9)
    knot_at = middle + front * (radius + band * 0.6)
    knot = lib.Ellipsoid("scarf_knot", tuple(knot_at), (band * 1.4, band * 1.1, band * 1.25), bone="chest")
    hang = lib.Tube("scarf_tail", [tuple(knot_at), tuple(knot_at + front * band * 0.8 - Vector((0, 0, band * 2.2))),
                                   tuple(knot_at + front * band * 0.9 - Vector((0, 0, band * 3.6)))],
                    [band * 1.5, band * 1.3, band * 0.6], flatten=0.6, thin=tuple(front), bone="chest", cap=0.6)
    for part in (scarf, knot, hang):
        part.hard = True
    return [scarf, knot, hang]


def face_rules(s, marks):
    head = marks["head"]
    radius = marks["head_radius"]
    tip = marks["snout_tip"]
    rules = []
    if features.get("mask", True):
        # One smooth shape from the muzzle's underside back to the cheek
        # tufts' roots, so the mask and the tufts are one white with one
        # border (two rules meeting left an orange notch between them).
        rules.append({"color": "white", "parts": ["cheek*"]})
        rules.append({"color": "white", "parts": ["snout", "head", "neck", "cheek*"],
                      "ellipsoid": {"centre": (0, (tip[1] + head[1] - radius * 0.1) * 0.5, tip[2] - s["snout_radius"] * 0.2),
                                    "radii": (radius * 0.87, (head[1] - tip[1]) * 0.5 + radius * 0.3, s["snout_radius"] * 1.0)}})
    return rules


def ear_rules():
    rules = [{"color": "inner", "parts": ["ear*"], "facing": (0, -1, 0.1), "min": 0.45, "to": 0.82}]
    if features.get("ear_tips", True):
        rules.append({"color": "dark", "parts": ["ear*"], "from": 0.7})
    return rules


def finishing_rules():
    rules = []
    if features.get("tail_tip", True):
        rules.append({"color": "white", "part": "tail", "from": 0.74})
    if features.get("scarf"):
        rules.append({"color": "scarf", "parts": ["scarf*"]})
    return rules


# --- the quadruped ----------------------------------------------------------

def quadruped(s):
    parts = []
    body_z = s["body_height"]
    front = -s["body_length"] * 0.5
    back = s["body_length"] * 0.5
    chest = s["chest_radius"]
    hip = s["hip_radius"]
    small = 0.01 * unit
    parts.append(lib.Tube("torso", [(0, front - small, body_z + small), (0, front * 0.3, body_z - small * 0.5),
                                    (0, back * 0.6, body_z - small * 0.4), (0, back + small, body_z + small * 0.4)],
                          [chest * 0.98, chest * 0.92, hip * 0.98, hip * 0.92], bone="spine"))
    parts.append(lib.Ellipsoid("chest", (0, front + small, body_z - small * 0.5), (chest * 0.95, chest * 1.0, chest * 1.08), bone="chest"))
    head = s["head_radius"]
    head_centre = Vector((0, front - s["neck_length"] * 0.55 - head * 0.35, s["head_height"]))
    neck_start = Vector((0, front - small * 0.5, body_z + chest * 0.35))
    neck_end = Vector((0, head_centre.y + head * 0.15, head_centre.z - head * 0.45))
    parts.append(lib.Tube("neck", [tuple(neck_start), tuple(neck_end)], [chest * 0.78, head * 0.62], bone="neck"))
    heads, marks = head_parts(s, head_centre)
    parts += heads
    if s.get("chest_tuft", 0.0) > 0.0:
        tuft = s["chest_tuft"]
        root = Vector((0, front - chest * 0.55, body_z - chest * 0.05))
        parts.append(lib.Tube("bib", [tuple(root), tuple(root + Vector((0, -tuft * 0.55, -tuft * 0.9))),
                                      tuple(root + Vector((0, -tuft * 0.45, -tuft * 1.6)))],
                              [tuft * 1.1, tuft * 0.7, tuft * 0.1], flatten=0.6, thin=(0, 1, 0), bone="chest", cap=0.4))
    leg_r = s["leg_radius"]
    paw_r = s["paw_radius"]
    spread = s["leg_spread"]
    legs = {}

    def front_leg(sign, part_name):
        side = part_name[-1]
        top = Vector((sign * spread, front + small * 0.5, body_z - chest * 0.25))
        elbow = Vector((sign * (spread + small * 0.3), front + small * 1.2, body_z * 0.5))
        wrist = Vector((sign * spread, front + small * 0.5, paw_r * 0.9))
        toe = Vector((sign * spread, front - paw_r * 1.4, paw_r * 0.45))
        legs["front." + side] = (top, elbow, wrist, toe)
        return lib.Tube(part_name, [tuple(top), tuple(elbow), tuple(wrist)], [leg_r * 1.35, leg_r, leg_r * 0.92], bone="upper_arm." + side)

    def hind_leg(sign, part_name):
        side = part_name[-1]
        top = Vector((sign * spread, back - small, body_z - hip * 0.1))
        knee = Vector((sign * (spread + small * 0.4), back - small * 2.5, body_z * 0.48))
        ankle = Vector((sign * spread, back - small * 0.5, paw_r * 0.9))
        toe = Vector((sign * spread, back - paw_r * 1.4, paw_r * 0.45))
        legs["back." + side] = (top, knee, ankle, toe)
        return lib.Tube(part_name, [tuple(top), tuple(knee), tuple(ankle)], [hip * 0.75, leg_r * 1.05, leg_r * 0.92], bone="thigh." + side)

    def paw(sign, part_name, y):
        return lib.Ellipsoid(part_name, (sign * spread, y - paw_r * 0.35, paw_r * 0.72), (paw_r, paw_r * 1.3, paw_r * 0.75),
                             bone="foot" + part_name[3:])
    parts += paired(front_leg, "front_leg")
    parts += paired(hind_leg, "hind_leg")
    parts += paired(lambda sign, part_name: paw(sign, part_name, front + small * 0.5), "paw_front")
    parts += paired(lambda sign, part_name: paw(sign, part_name, back - small * 0.5), "paw_back")
    tail, tail_points = tail_part(s, (0, back + hip * 0.55, body_z + hip * 0.3))
    parts.append(tail)
    if features.get("scarf"):
        parts += scarf_parts(neck_start, neck_end, chest * 0.78, head * 0.62)
    marks.update({"body_z": body_z, "front": front, "back": back, "tail": tail_points, "legs": legs,
                  "neck": (tuple(neck_start), tuple(neck_end))})
    rules = face_rules(s, marks)
    if s.get("chest_tuft", 0.0) > 0.0:
        rules.append({"color": "white", "parts": ["bib"]})
    rules.append({"color": "white", "ellipsoid": {"centre": (0, front - 0.06 * unit, body_z - small),
                                                  "radii": (chest * 0.62, 0.09 * unit, chest * 1.0)}})
    rules.append({"color": "white", "parts": ["torso", "chest"], "below": body_z - chest * 0.62})
    if features.get("socks", True):
        rules.append({"color": "dark", "parts": ["front_leg*", "hind_leg*", "paw*"], "below": body_z * 0.36})
    rules += ear_rules() + finishing_rules()
    return parts, marks, rules


def quadruped_bones(marks, eyes):
    front, back, body_z = marks["front"], marks["back"], marks["body_z"]
    neck_start, neck_end = marks["neck"]
    hips_head = Vector((0, back, body_z))
    spine_head = Vector((0, back * 0.1, body_z))
    chest_head = Vector((0, front * 0.6, body_z + 0.005 * unit))
    bones = [
        ("root", (0, 0, 0), (0, -0.1 * unit, 0), None, False),
        ("hips", tuple(hips_head), tuple(spine_head), "root", False),
        ("spine", tuple(spine_head), tuple(chest_head), "hips", True),
        ("chest", tuple(chest_head), neck_start, "spine", True),
        ("neck", neck_start, neck_end, "chest", True),
        ("head", neck_end, marks["head_top"], "neck", True),
    ]
    for side in ("L", "R"):
        base, tip = marks["ears"]["ear." + side]
        bones.append(("ear." + side, base, tip, "head", False))
        centre, normal = eyes[side]
        bones.append(("eye." + side, tuple(centre), tuple(centre + normal * 0.03 * unit), "head", False))
    tail = marks["tail"]
    for index in range(len(tail) - 1):
        bones.append(("tail%d" % (index + 1), tail[index], tail[index + 1], "hips" if index == 0 else "tail%d" % index, index > 0))
    for side in ("L", "R"):
        top, elbow, wrist, toe = marks["legs"]["front." + side]
        bones += [("upper_arm." + side, tuple(top), tuple(elbow), "chest", False),
                  ("forearm." + side, tuple(elbow), tuple(wrist), "upper_arm." + side, True),
                  ("foot_front." + side, tuple(wrist), tuple(toe), "forearm." + side, True)]
        top, knee, ankle, toe = marks["legs"]["back." + side]
        bones += [("thigh." + side, tuple(top), tuple(knee), "hips", False),
                  ("shin." + side, tuple(knee), tuple(ankle), "thigh." + side, True),
                  ("foot_back." + side, tuple(ankle), tuple(toe), "shin." + side, True)]
    return bones


# --- the biped --------------------------------------------------------------

def biped(s):
    parts = []
    small = 0.01 * unit
    foot_r = s["foot_radius"]
    pelvis_z = s["leg_length"] + foot_r * 0.9
    pelvis_r = s["pelvis_radius"]
    chest_r = s["chest_radius"]
    torso = s["torso_length"]
    chest_top = pelvis_z + torso
    parts.append(lib.Tube("torso", [(0, small * 0.5, pelvis_z - small), (0, 0, pelvis_z + torso * 0.5), (0, -small * 0.4, chest_top)],
                          [pelvis_r, (pelvis_r + chest_r) * 0.5, chest_r], bone="spine"))
    parts.append(lib.Ellipsoid("belly", (0, -small * 1.2, pelvis_z + torso * 0.25), (pelvis_r, pelvis_r * 0.95, pelvis_r * 1.08), bone="hips"))
    head = s["head_radius"]
    neck_start = Vector((0, 0, chest_top - small))
    neck_end = Vector((0, -small * 0.4, chest_top + s["neck_length"]))
    parts.append(lib.Tube("neck", [tuple(neck_start), tuple(neck_end)], [chest_r * 0.72, head * 0.42], bone="neck"))
    head_centre = Vector((0, -small * 0.8, chest_top + s["neck_length"] + head * 0.78))
    heads, marks = head_parts(s, head_centre)
    parts += heads
    legs = {}
    arms = {}
    hip_w = s["hip_width"]
    leg_r = s["leg_radius"]

    def leg(sign, part_name):
        side = part_name[-1]
        top = Vector((sign * hip_w, 0, pelvis_z - small))
        knee = Vector((sign * hip_w * 1.06, -small * 1.2, (pelvis_z + foot_r) * 0.5))
        ankle = Vector((sign * hip_w * 1.08, 0, foot_r * 0.9))
        toe = Vector((sign * hip_w * 1.08, -s["foot_length"] * 1.25, foot_r * 0.45))
        legs[side] = (top, knee, ankle, toe)
        return lib.Tube(part_name, [tuple(top), tuple(knee), tuple(ankle)], [leg_r * 1.25, leg_r * 0.95, leg_r * 0.9], bone="thigh." + side)

    def foot(sign, part_name):
        return lib.Ellipsoid(part_name, (sign * hip_w * 1.08, -s["foot_length"] * 0.35, foot_r * 0.72),
                             (foot_r, s["foot_length"], foot_r * 0.74), bone="foot." + part_name[-1])
    shoulder_z = chest_top - small * 2.0
    arm_r = s["arm_radius"]
    arm_len = s["arm_length"]
    shoulder_w = s["shoulder_width"]

    def arm(sign, part_name):
        side = part_name[-1]
        top = Vector((sign * shoulder_w, 0, shoulder_z))
        elbow = top + Vector((sign * arm_len * 0.28, small * 0.6, -arm_len * 0.42))
        wrist = elbow + Vector((sign * arm_len * 0.16, -small * 0.8, -arm_len * 0.42))
        hand_tip = wrist + Vector((sign * arm_len * 0.06, -small * 0.2, -s["hand_radius"] * 1.6))
        arms[side] = (top, elbow, wrist, hand_tip)
        return lib.Tube(part_name, [tuple(top), tuple(elbow), tuple(wrist)], [arm_r * 1.25, arm_r * 0.95, arm_r * 0.9], bone="upper_arm." + side)

    def hand(sign, part_name):
        side = part_name[-1]
        top, elbow, wrist, hand_tip = arms[side]
        centre = wrist.lerp(hand_tip, 0.45)
        hand_r = s["hand_radius"]
        return lib.Ellipsoid(part_name, tuple(centre), (hand_r * 0.95, hand_r, hand_r * 1.1), bone="hand." + side)
    parts += paired(leg, "leg")
    parts += paired(foot, "foot")
    parts += paired(arm, "arm")
    parts += paired(hand, "hand")
    tail, tail_points = tail_part(s, (0, pelvis_r * 0.7, pelvis_z - small * 0.5))
    parts.append(tail)
    if features.get("scarf"):
        parts += scarf_parts(neck_start, neck_end, chest_r * 0.72, head * 0.42)
    marks.update({"pelvis_z": pelvis_z, "chest_top": chest_top, "tail": tail_points, "legs": legs, "arms": arms,
                  "neck": (tuple(neck_start), tuple(neck_end))})
    rules = face_rules(s, marks)
    rules.append({"color": "white", "parts": ["belly", "torso"],
                  "ellipsoid": {"centre": (0, -pelvis_r * 0.9, pelvis_z + torso * 0.3), "radii": (pelvis_r * 0.7, pelvis_r * 0.6, torso * 0.65)}})
    if features.get("socks", True):
        rules.append({"color": "dark", "parts": ["leg*", "foot*"], "below": pelvis_z * 0.42})
        rules.append({"color": "dark", "parts": ["hand*"]})
        rules.append({"color": "dark", "parts": ["arm*"], "from": 0.78})
    rules += ear_rules() + finishing_rules()
    return parts, marks, rules


def biped_bones(marks, eyes):
    pelvis_z, chest_top = marks["pelvis_z"], marks["chest_top"]
    neck_start, neck_end = marks["neck"]
    spine_head = Vector((0, 0, pelvis_z + (chest_top - pelvis_z) * 0.35))
    chest_head = Vector((0, 0, pelvis_z + (chest_top - pelvis_z) * 0.7))
    bones = [
        ("root", (0, 0, 0), (0, -0.1 * unit, 0), None, False),
        ("hips", (0, 0, pelvis_z), tuple(spine_head), "root", False),
        ("spine", tuple(spine_head), tuple(chest_head), "hips", True),
        ("chest", tuple(chest_head), neck_start, "spine", True),
        ("neck", neck_start, neck_end, "chest", True),
        ("head", neck_end, marks["head_top"], "neck", True),
    ]
    for side in ("L", "R"):
        base, tip = marks["ears"]["ear." + side]
        bones.append(("ear." + side, base, tip, "head", False))
        centre, normal = eyes[side]
        bones.append(("eye." + side, tuple(centre), tuple(centre + normal * 0.03 * unit), "head", False))
    tail = marks["tail"]
    for index in range(len(tail) - 1):
        bones.append(("tail%d" % (index + 1), tail[index], tail[index + 1], "hips" if index == 0 else "tail%d" % index, index > 0))
    for side in ("L", "R"):
        top, elbow, wrist, hand_tip = marks["arms"][side]
        bones += [("upper_arm." + side, tuple(top), tuple(elbow), "chest", False),
                  ("forearm." + side, tuple(elbow), tuple(wrist), "upper_arm." + side, True),
                  ("hand." + side, tuple(wrist), tuple(hand_tip), "forearm." + side, True)]
        top, knee, ankle, toe = marks["legs"][side]
        bones += [("thigh." + side, tuple(top), tuple(knee), "hips", False),
                  ("shin." + side, tuple(knee), tuple(ankle), "thigh." + side, True),
                  ("foot." + side, tuple(ankle), tuple(toe), "shin." + side, True)]
    return bones


# --- the face: eyes with a glint, a nose -------------------------------------

def mirrored_rotation(rotation):
    flip = Matrix.Diagonal((-1.0, 1.0, 1.0))
    return flip @ rotation @ flip


def add_face(body, s, marks):
    """Eyes (a dark oval with a white glint) and a nose, each a closed piece
    standing on the head's surface where a ray from in front meets it; the
    right side is the left mirrored exactly. With features.anime_eyes the eyes
    are bigger and each gains a coloured iris, a pupil and a second, smaller
    highlight -- the anime eye run 6's agent cut by hand in bmesh. Answers the
    pieces' vertex indices by bone, where the eyes landed and what was made."""
    anime = bool(features.get("anime_eyes", False))
    head = Vector(marks["head"])
    radius = marks["head_radius"]
    yaw = math.radians(s["eye_yaw"])
    pitch = math.radians(s["eye_pitch"])
    look = Vector((math.sin(yaw) * math.cos(pitch), -math.cos(yaw) * math.cos(pitch), math.sin(pitch)))
    location, normal = lib.surface_hit(body, head + look * radius * 3.0, -look)
    if location is None:
        raise lib.Refused("the eyes found no head to stand on at eye_yaw %g and eye_pitch %g (shape)" % (s["eye_yaw"], s["eye_pitch"]))
    width = s["eye_width"] * (1.12 if anime else 1.0)
    height = s["eye_height"] * (1.3 if anime else 1.0)
    depth = width * 0.55
    frame = Matrix.Rotation(-math.radians(s["eye_tilt"]), 3, normal) @ lib.frame_from(normal, (0, 0, 1))
    eye_centre = location - normal * depth * 0.45
    eye_material = lib.material_for(body.name + "_eye", palette["eye"], roughness=0.35)
    glint_material = lib.material_for(body.name + "_glint", palette["glint"], emission=palette["glint"], strength=0.6)
    nose_material = lib.material_for(body.name + "_nose", palette["nose"], roughness=0.4)
    up_axis = frame.col[1]
    out_axis = frame.col[0]
    glint_centre = eye_centre + up_axis * height * 0.38 + out_axis * width * 0.3 + normal * depth * 0.62
    glint = (width * 0.34, width * 0.374, depth * 0.45)
    if anime:
        glint = (width * 0.3, width * 0.33, depth * 0.4)
        glint_centre = eye_centre + up_axis * height * 0.34 + out_axis * width * 0.28 + normal * depth * 0.72
    # (name, centre, size, rotation, material, bone, is_glint), the left side;
    # the right is each mirrored.
    left = [("eye", eye_centre, (width, height, depth), eye_material, False)]
    if anime:
        iris_material = lib.material_for(body.name + "_iris", palette.get("iris", palette["eye"]), roughness=0.3,
                                         emission=palette.get("iris", palette["eye"]), strength=0.15)
        iris_centre = eye_centre - up_axis * height * 0.08 + normal * depth * 0.3
        pupil_centre = eye_centre - up_axis * height * 0.1 + normal * depth * 0.48
        second_centre = eye_centre - up_axis * height * 0.3 - out_axis * width * 0.22 + normal * depth * 0.74
        left.append(("iris", iris_centre, (width * 0.8, height * 0.74, depth * 0.62), iris_material, False))
        left.append(("pupil", pupil_centre, (width * 0.36, height * 0.36, depth * 0.5), eye_material, False))
        left.append(("glint", glint_centre, glint, glint_material, True))
        left.append(("glint2", second_centre, (width * 0.14, width * 0.14, depth * 0.3), glint_material, True))
    else:
        left.append(("glint", glint_centre, glint, glint_material, True))
    pieces = []
    materials = []
    bones = []
    glint_pieces = []
    for name_part, centre, size, material, is_glint in left:
        segments, rings = (20, 12) if name_part in ("eye", "iris") else (12, 8)
        for side, at, rotation in (("L", centre, frame), ("R", mirror(centre), mirrored_rotation(frame))):
            if is_glint:
                glint_pieces.append(len(pieces))
            pieces.append(lib.Ellipsoid(name_part + "." + side, tuple(at), size, rotation, segments=segments, rings=rings))
            materials.append(material)
            bones.append("eye." + side)
    tip = Vector(marks["snout_tip"])
    nose_at, nose_normal = lib.surface_hit(body, Vector((0.0, tip.y - 0.3 * unit, tip.z + s["nose_radius"] * 0.4)), (0, 1, 0))
    if nose_at is not None:
        nose_radius = s["nose_radius"]
        nose_normal = Vector((0.0, nose_normal.y, nose_normal.z)).normalized()
        nose_frame = lib.frame_from(nose_normal, (0, 0, 1))
        pieces.append(lib.Ellipsoid("nose", tuple(nose_at - nose_normal * nose_radius * 0.25),
                                    (nose_radius * 1.3, nose_radius * 0.85, nose_radius * 0.9), nose_frame, segments=16, rings=10))
        materials.append(nose_material)
        bones.append("head")
    indices = lib.join_pieces(body, pieces, materials)
    rigid = {}
    for bone, group in zip(bones, indices):
        rigid.setdefault(bone, []).extend(group)
    glints = [index for piece in glint_pieces for index in indices[piece]]
    body["zigame_parts"] = 1 + len(pieces)
    eyes = {"L": (eye_centre.copy(), normal.copy()), "R": (mirror(eye_centre), Vector((-normal.x, normal.y, normal.z)))}
    made = {"eyes": 2, "glints": len(glint_pieces), "nose": 1 if nose_at is not None else 0,
            "irises": 2 if anime else 0, "pupils": 2 if anime else 0, "anime_eyes": anime,
            "eye_centre": [round(value, 4) for value in eye_centre], "eye_size": [round(width, 4), round(height, 4)]}
    return rigid, glints, eyes, made


# --- clips -------------------------------------------------------------------
#
# Each clip is a function of t in [0, 1] posing every bone: the body by
# rotations and offsets, each leg by IK onto a paw target, the tail as a wave
# down its chain, the ears and the eyes (a blink is the eye bone squashed).

def rot_x(degrees):
    return Matrix.Rotation(math.radians(degrees), 3, "X")


def rot_y(degrees):
    return Matrix.Rotation(math.radians(degrees), 3, "Y")


def rot_z(degrees):
    return Matrix.Rotation(math.radians(degrees), 3, "Z")


def tail_wave(poser, sway, lift, base_lift=0.0):
    """Every tail bone turned by its share of a wave: `sway(index)` and
    `lift(index)` in degrees (about Z and X), the first also by `base_lift`."""
    index = 1
    while ("tail%d" % index) in poser.bones:
        rotation = rot_z(sway(index)) @ rot_x(lift(index) + (base_lift if index == 1 else 0.0))
        poser.follow("tail%d" % index, rotation)
        index += 1


def lag(t, index, per_bone=0.03):
    """A non-looping clip's time for the `index`th bone down a chain: a
    little behind the root's, yet at 0 and 1 together (the clip ends where
    it began)."""
    delay = per_bone * index
    return min(max(t * (1.0 + delay) - delay, 0.0), 1.0)


def head_and_face(poser, t, yaw=0.0, pitch=0.0, ears=(0.0, 0.0), blink=0.0):
    poser.follow("neck", rot_z(yaw * 0.4) @ rot_x(pitch * 0.4))
    poser.follow("head", rot_z(yaw * 0.6) @ rot_x(pitch * 0.6))
    for side, angle in zip(("L", "R"), ears):
        poser.follow("ear." + side, rot_x(angle))
        squash = max(1.0 - blink, 0.08)
        poser.follow("eye." + side, scale=(1.0, 1.0, squash))


def gait(t, offset, duty, reach, lift):
    """Where a paw is in a step cycle: (forward offset, height, curl 0..1).
    Planted for `duty` of the cycle, sliding from `reach` ahead to `reach`
    behind; then lifted forward along an arc."""
    phase = (t - offset) % 1.0
    if phase < duty:
        s = phase / duty
        return -reach + 2.0 * reach * s, 0.0, 0.0
    u = (phase - duty) / (1.0 - duty)
    eased = u * u * (3.0 - 2.0 * u)
    return reach - 2.0 * reach * eased, lift * math.sin(math.pi * u), math.sin(math.pi * u)


def quadruped_pose(poser, clip_name, t, marks):
    rest = poser.rest
    body_pivot = Vector((0, 0, marks["body_z"]))
    legs = {"front.L": ("upper_arm.L", "forearm.L", "foot_front.L", (0, 1, 0)),
            "front.R": ("upper_arm.R", "forearm.R", "foot_front.R", (0, 1, 0)),
            "back.L": ("thigh.L", "shin.L", "foot_back.L", (0, -1, 0)),
            "back.R": ("thigh.R", "shin.R", "foot_back.R", (0, -1, 0))}
    targets = {}
    curls = {}
    if clip_name == "idle":
        breath = math.sin(4.0 * math.pi * t)
        dz, pitch, bend = 0.002 * unit * breath, 0.6 * breath, 0.8 * breath
        yaw = 11.0 * math.sin(2.0 * math.pi * t) + 4.0 * math.sin(6.0 * math.pi * t)
        head_pitch = 4.0 * math.sin(4.0 * math.pi * t + 1.0)
        ears = (-22.0 * lib.pulse(t, 0.56, 0.05), -22.0 * lib.pulse(t, 0.2, 0.05))
        blink = lib.pulse(t, 0.82, 0.04)
        sway = lambda index: 12.0 * math.sin(2.0 * math.pi * t - index * 0.5)
        tail_lift = lambda index: 3.0 * math.sin(4.0 * math.pi * t - index * 0.5)
        base_lift = 0.0
        for key in legs:
            targets[key] = Vector(rest[legs[key][2]].translation)
            curls[key] = 0.0
    elif clip_name in ("run", "walk"):
        running = clip_name == "run"
        offsets = {"back.L": 0.0, "back.R": 0.08, "front.L": 0.5, "front.R": 0.58} if running else \
            {"back.L": 0.0, "front.L": 0.25, "back.R": 0.5, "front.R": 0.75}
        duty = 0.4 if running else 0.62
        reach = (0.055 if running else 0.04) * unit
        lift = (0.05 if running else 0.03) * unit
        if running:
            dz = -0.012 * unit * math.cos(4.0 * math.pi * (t - 0.24))
            pitch = -6.0 * math.sin(2.0 * math.pi * (t - 0.1))
            bend = 5.0 * math.sin(2.0 * math.pi * (t - 0.35))
        else:
            dz = -0.004 * unit * math.cos(4.0 * math.pi * (t - 0.1))
            pitch = -1.5 * math.sin(4.0 * math.pi * t)
            bend = 1.5 * math.sin(2.0 * math.pi * t)
        yaw = 0.0
        head_pitch = -pitch * 0.8
        ears = (-24.0 + 4.0 * math.sin(4.0 * math.pi * t), -24.0 + 4.0 * math.sin(4.0 * math.pi * t + 0.6)) if running else \
            (-8.0, -8.0)
        blink = 0.0
        swing = 1.0 if running else 0.6
        sway = lambda index: 6.0 * swing * math.sin(2.0 * math.pi * t - index * 0.7)
        tail_lift = lambda index: 8.0 * swing * math.sin(2.0 * math.pi * t - index * 0.9)
        base_lift = -22.0 if running else -8.0
        for key, offset in offsets.items():
            forward, height, curl = gait(t, offset, duty, reach, lift)
            target = Vector(rest[legs[key][2]].translation)
            target.y -= forward
            target.z += height
            targets[key] = target
            curls[key] = curl
    else:  # jump
        dz = lib.curve([(0, 0), (0.2, -0.045), (0.3, 0.05), (0.42, 0.11), (0.56, 0.1), (0.68, -0.012), (0.78, -0.04), (1.0, 0)], t) * unit
        pitch = lib.curve([(0, 0), (0.2, 4), (0.3, -15), (0.45, -4), (0.6, 8), (0.7, 4), (0.82, -2), (1, 0)], t)
        bend = lib.curve([(0, 0), (0.2, 4), (0.32, -8), (0.5, 6), (0.7, -3), (1, 0)], t)
        yaw = 0.0
        head_pitch = -pitch * 0.6 + lib.curve([(0, 0), (0.2, 6), (0.35, -6), (0.7, 4), (1, 0)], t)
        ear_angle = lib.curve([(0, 0), (0.25, -30), (0.5, -20), (0.68, 14), (0.85, -5), (1, 0)], t)
        ears = (ear_angle, ear_angle)
        blink = 0.0
        sway = lambda index: 0.0
        tail_lift = lambda index: lib.curve([(0, 0), (0.2, -8), (0.32, 22), (0.5, -14), (0.7, 10), (0.85, -4), (1, 0)], lag(t, index))
        base_lift = 0.0
        front = lib.curve([(0, (0, 0)), (0.22, (0, 0)), (0.3, (0.03, 0.06)), (0.45, (0.045, 0.13)), (0.58, (0.05, 0.09)),
                           (0.66, (0.015, 0.0)), (0.75, (0, 0)), (1, (0, 0))], t)
        hind = lib.curve([(0, (0, 0)), (0.28, (0, 0)), (0.36, (-0.05, 0.07)), (0.48, (-0.02, 0.12)), (0.62, (0, 0.08)),
                          (0.72, (0, 0)), (1, (0, 0))], t)
        curl_front = lib.curve([(0, 0), (0.25, 0), (0.32, 1.0), (0.55, 0.3), (0.64, 0), (1, 0)], t)
        curl_hind = lib.curve([(0, 0), (0.3, 0), (0.38, 1.0), (0.6, 0.3), (0.7, 0), (1, 0)], t)
        for key in legs:
            pair = front if key.startswith("front") else hind
            target = Vector(rest[legs[key][2]].translation)
            target.y -= pair[0] * unit
            target.z += max(pair[1], 0.0) * unit
            targets[key] = target
            curls[key] = curl_front if key.startswith("front") else curl_hind
    poser.follow("root")
    poser.follow("hips", rot_x(pitch), pivot=body_pivot, offset=(0, 0, dz))
    poser.follow("spine", rot_x(bend * 0.5))
    poser.follow("chest", rot_x(bend * 0.5))
    head_and_face(poser, t, yaw, head_pitch, ears, blink)
    tail_wave(poser, sway, tail_lift, base_lift)
    for key, (upper, lower, foot, pole) in legs.items():
        curl = curls[key] * (40.0 if key.startswith("front") else 55.0)
        poser.leg(upper, lower, foot, targets[key], pole, rot_x(-curl if key.startswith("front") else curl))


def biped_pose(poser, clip_name, t, marks):
    rest = poser.rest
    pelvis = Vector((0, 0, marks["pelvis_z"]))
    legs = {"L": ("thigh.L", "shin.L", "foot.L", (0, -1, 0)), "R": ("thigh.R", "shin.R", "foot.R", (0, -1, 0))}
    targets = {}
    curls = {}
    arm_swing = {"L": 0.0, "R": 0.0}
    arm_out = 0.0
    elbow = 0.0
    if clip_name == "idle":
        breath = math.sin(4.0 * math.pi * t)
        dz, lean, side_shift = 0.002 * unit * breath, 0.8 * breath, 0.004 * unit * math.sin(2.0 * math.pi * t)
        twist = 0.0
        yaw = 12.0 * math.sin(2.0 * math.pi * t) + 4.0 * math.sin(6.0 * math.pi * t)
        head_pitch = 4.0 * math.sin(4.0 * math.pi * t + 1.0)
        ears = (-20.0 * lib.pulse(t, 0.56, 0.05), -20.0 * lib.pulse(t, 0.22, 0.05))
        blink = lib.pulse(t, 0.82, 0.04)
        arm_swing = {"L": 3.0 * math.sin(2.0 * math.pi * t), "R": -3.0 * math.sin(2.0 * math.pi * t)}
        elbow = 8.0 + 2.0 * breath
        sway = lambda index: 14.0 * math.sin(2.0 * math.pi * t - index * 0.5)
        tail_lift = lambda index: 3.0 * math.sin(4.0 * math.pi * t - index * 0.5)
        base_lift = 0.0
        for key in legs:
            targets[key] = Vector(rest[legs[key][2]].translation)
            curls[key] = 0.0
    elif clip_name in ("run", "walk"):
        running = clip_name == "run"
        duty = 0.36 if running else 0.6
        reach = (0.07 if running else 0.045) * unit
        lift = (0.07 if running else 0.035) * unit
        dz = -(0.014 if running else 0.005) * unit * math.cos(4.0 * math.pi * (t - duty * 0.5))
        lean = 12.0 if running else 4.0
        side_shift = 0.0
        twist = (9.0 if running else 5.0) * math.sin(2.0 * math.pi * t)
        yaw = -twist * 0.6
        head_pitch = -lean * 0.7
        ears = (-26.0, -26.0) if running else (-8.0, -8.0)
        blink = 0.0
        swing = 45.0 if running else 22.0
        arm_swing = {"L": -swing * math.cos(2.0 * math.pi * t), "R": swing * math.cos(2.0 * math.pi * t)}
        elbow = 70.0 if running else 25.0
        sway = lambda index: (10.0 if running else 6.0) * math.sin(2.0 * math.pi * t - index * 0.7)
        tail_lift = lambda index: 6.0 * math.sin(4.0 * math.pi * t - index * 0.9)
        base_lift = -20.0 if running else -6.0
        for key, offset in (("L", 0.0), ("R", 0.5)):
            forward, height, curl = gait(t, offset, duty, reach, lift)
            target = Vector(rest[legs[key][2]].translation)
            target.y -= forward
            target.z += height
            targets[key] = target
            curls[key] = curl
    else:  # jump
        dz = lib.curve([(0, 0), (0.18, -0.05), (0.3, 0.04), (0.42, 0.1), (0.56, 0.09), (0.68, -0.015), (0.78, -0.045), (1.0, 0)], t) * unit
        lean = lib.curve([(0, 0), (0.18, 14), (0.3, -6), (0.5, 2), (0.66, 10), (0.8, 4), (1, 0)], t)
        side_shift = 0.0
        twist = 0.0
        yaw = 0.0
        head_pitch = lib.curve([(0, 0), (0.18, 8), (0.32, -12), (0.6, 0), (0.72, 6), (1, 0)], t)
        ear_angle = lib.curve([(0, 0), (0.25, -32), (0.5, -18), (0.68, 16), (0.85, -5), (1, 0)], t)
        ears = (ear_angle, ear_angle)
        blink = 0.0
        swing = lib.curve([(0, 0), (0.18, 40), (0.3, -150), (0.5, -120), (0.66, -30), (0.8, 10), (1, 0)], t)
        arm_swing = {"L": swing, "R": swing}
        arm_out = lib.curve([(0, 0), (0.3, 12), (0.55, 20), (0.7, 6), (1, 0)], t)
        elbow = lib.curve([(0, 8), (0.18, 30), (0.3, 10), (0.5, 20), (0.7, 40), (1, 8)], t)
        sway = lambda index: 0.0
        tail_lift = lambda index: lib.curve([(0, 0), (0.18, -10), (0.32, 24), (0.5, -14), (0.7, 12), (0.85, -4), (1, 0)], lag(t, index))
        base_lift = 0.0
        tuck = lib.curve([(0, (0, 0)), (0.28, (0, 0)), (0.38, (0.01, 0.08)), (0.5, (0.03, 0.14)), (0.62, (0.02, 0.08)),
                          (0.7, (0, 0)), (1, (0, 0))], t)
        curl = lib.curve([(0, 0), (0.28, 0), (0.36, 1.0), (0.6, 0.4), (0.68, 0), (1, 0)], t)
        for key in legs:
            target = Vector(rest[legs[key][2]].translation)
            target.y -= tuck[0] * unit
            target.z += max(tuck[1], 0.0) * unit
            targets[key] = target
            curls[key] = curl
    poser.follow("root")
    poser.follow("hips", rot_z(twist) @ rot_x(lean * 0.4), pivot=pelvis, offset=(side_shift, 0, dz))
    poser.follow("spine", rot_z(-twist * 0.5) @ rot_x(lean * 0.3))
    poser.follow("chest", rot_z(-twist * 0.7) @ rot_x(lean * 0.3))
    head_and_face(poser, t, yaw, head_pitch, ears, blink)
    tail_wave(poser, sway, tail_lift, base_lift)
    for side, sign in (("L", 1.0), ("R", -1.0)):
        poser.follow("upper_arm." + side, rot_y(-sign * arm_out) @ rot_x(arm_swing[side]))
        poser.follow("forearm." + side, rot_x(-elbow))
        poser.follow("hand." + side)
    for key, (upper, lower, foot, pole) in legs.items():
        poser.leg(upper, lower, foot, targets[key], pole, rot_x(curls[key] * 50.0))


CLIP_SECONDS = {"idle": 2.4, "walk": 0.9, "run": 0.4, "jump": 0.9}
BIPED_SECONDS = {"idle": 2.4, "walk": 0.9, "run": 0.5, "jump": 0.9}


# --- build -------------------------------------------------------------------

lib.ensure_object_mode()
lib.clear_scene()
scene = bpy.context.scene
scene.render.fps = fps
scene.render.fps_base = 1.0

parts, marks, rules = quadruped(shape) if kind == "quadruped" else biped(shape)
# The face's pieces take ~1,500 triangles (~3,100 with anime_eyes) and the
# colour borders' cuts add about a tenth to the body: fuse to what is left.
default_face_budget = 3200 if features.get("anime_eyes", False) else 1500
face_budget = int(p.get("face_budget", default_face_budget))
body, field = lib.fuse(name, parts, voxel, budget=max(int((budget - face_budget) * 0.9), 1000), symmetric=True,
                       blend=float(p.get("blend", 2.0)) * voxel)
regions = lib.Regions(parts, surface=field)
counts = lib.paint(body, regions, rules, palette, "fur")
body_vertices = len(body.data.vertices)
rigid, glints, eyes, face = add_face(body, shape, marks)
# The body shades by the surface it was sculpted to (the toon bands follow
# the form, not the decimate's triangles); the face's pieces keep their own.
lib.field_normals(body, field, vertices=range(body_vertices))
uvs = zigame.stage("uvs", {"object": body.name})
# The face's pieces draw no ink of their own (COLOR_0 alpha 0: the outline's
# width there is nothing); the body's outline frames them.
piece_set = set(index for group in rigid.values() for index in group)
lib.write_colors(body)
layer = body.data.color_attributes.get("Col")
if layer is not None:
    for polygon in body.data.polygons:
        if polygon.vertices[0] in piece_set:
            for loop_index in polygon.loop_indices:
                colour = layer.data[loop_index].color
                layer.data[loop_index].color = (colour[0], colour[1], colour[2], 0.0)

bones = quadruped_bones(marks, eyes) if kind == "quadruped" else biped_bones(marks, eyes)
rig = lib.build_armature(p.get("rig_name") or (name + "Rig"), bones)
most, unweighted = lib.skin(body, rig, rigid)

made = []
pose = quadruped_pose if kind == "quadruped" else biped_pose
seconds = CLIP_SECONDS if kind == "quadruped" else BIPED_SECONDS
for clip in clips:
    frames = max(int(round(seconds[clip] * fps)), 2)
    lib.bake_clip(rig, clip, frames, lambda poser, t, clip=clip: pose(poser, clip, t, marks))
    made.append({"name": clip, "frames": frames, "seconds": round(frames / float(fps), 3)})
lib.clear_pose(rig)
bpy.context.view_layer.update()

silhouette = lib.silhouette([body], view="three_quarter")
low, high = lib.world_bounds(body)
ears = [part.name for part in parts if part.name.startswith("ear.")]
zigame.result({
    "ok": unweighted == 0 and most <= 4,
    "object": body.name,
    "armature": rig.name,
    "kind": kind,
    "preset": p.get("preset", "fox"),
    "triangles": lib.triangles_of(body),
    "vertices": len(body.data.vertices),
    "budget": budget,
    "parts": int(body.get("zigame_parts", 1)),
    "regions": counts,
    "materials": [slot.material.name for slot in body.material_slots if slot.material],
    "face": face,
    "ears": len(ears),
    "tail": any(part.name == "tail" for part in parts),
    "bones": len(rig.data.bones),
    "max_influences": most,
    "unweighted_vertices": unweighted,
    "clips": made,
    "smoothness": lib.smoothness(body),
    "silhouette": silhouette,
    "height": round(high.z - low.z, 4),
    "uvs": uvs.get("uv_layers") if isinstance(uvs, dict) else None,
})
