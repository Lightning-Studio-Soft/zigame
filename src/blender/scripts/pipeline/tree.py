# Stage: tree. A stylised tree (docs/ASSETS.md -> "Made to a bar"): a trunk
# with a root flare and a gentle lean, branches that reach into a canopy of
# soft puffs fused into one cloud, the leaves lighter where they face the sky
# and darker beneath -- A Short Hike's or Animal Crossing's tree, never a
# sphere on a stick. Or a pine: tiers of drooping, scalloped skirts. One
# smooth piece, mapped, rigged with a trunk, a top and a canopy bone and a
# looping "sway" clip.
#
# params:
#   name: string = "Tree" -- the object's name in the file
#   kind: "round" | "pine" = "round" -- a leafy tree or a pine
#   height: number(>0) = 3.0 -- the whole tree (m)
#   trunk: number(>0) -- the trunk radius (m); default 5 % of the height
#   lean: number = 0.08 -- the trunk's lean, as a share of the height
#   canopy: number(>0) -- the canopy radius (m); default 37 % of the height (round) or 30 % (pine)
#   puffs: integer(0..200) -- canopy puffs, or a pine's tiers; default 7 (round) or 4 (pine)
#   branches: integer(0..100) -- branches into the canopy; default 3 (round) or 0 (pine)
#   roots: integer(0..100) = 4 -- root flares at the base
#   seed: integer = 5 -- another seed, another tree
#   sway: boolean = true -- add the looping sway clip
#   sway_degrees: number(0..90) = 2.5 -- how far the canopy sways (degrees)
#   sway_seconds: number(0..) = 2.6 -- the sway loop's length (s)
#   palette: object{bark, leaves, leaves_light, leaves_dark} of colour = {"bark": "#8a5a3c", "leaves": "#5aa84f", "leaves_light": "#8fd16a", "leaves_dark": "#3e7b48"} -- colours
#       (#rrggbb) laid over these, region by region
#   triangle_budget: integer(0..) = 5000 -- the most triangles to keep; 0 keeps every one
#   fps: integer(1..240) = 30 -- the sway clip's frame rate
#   voxel: number(>0) -- the remesh voxel size (m); default 1/90 of the height
#   rig_name: string -- the armature's name; default the tree's name plus "Rig"
#
import math

import bpy
import numpy as np
from mathutils import Matrix, Vector

lib = zigame.lib
p = zigame.params

name = p.get("name", "Tree")
kind = p.get("kind", "round")
height = float(p.get("height", 3.0))
trunk_radius = float(p.get("trunk", height * 0.05))
lean = float(p.get("lean", 0.08)) * height
canopy = float(p.get("canopy", height * (0.37 if kind == "round" else 0.3)))
puffs = int(p.get("puffs", 7 if kind == "round" else 4))
branch_count = int(p.get("branches", 3 if kind == "round" else 0))
root_count = int(p.get("roots", 4))
seed = int(p.get("seed", 5))
sway = bool(p.get("sway", True))
sway_degrees = float(p.get("sway_degrees", 2.5))
budget = int(p.get("triangle_budget", 5000))
fps = int(p.get("fps", 30))
voxel = float(p.get("voxel", height / 90.0))
palette = lib.palette_of({"bark": "#8a5a3c", "leaves": "#5aa84f", "leaves_light": "#8fd16a", "leaves_dark": "#3e7b48"},
                         p.get("palette"))

lib.ensure_object_mode()
lib.clear_scene()
scene = bpy.context.scene
scene.render.fps = fps
scene.render.fps_base = 1.0
rng = np.random.RandomState(seed & 0x7FFFFFFF)
golden = math.pi * (3.0 - math.sqrt(5.0))

parts = []
# The canopy's centre leans with the trunk.
if kind == "round":
    centre = Vector((lean, 0.0, height - canopy * 0.95))
    trunk_top = centre + Vector((0.0, 0.0, -canopy * 0.2))
else:
    centre = Vector((lean * 0.5, 0.0, height * 0.55))
    trunk_top = Vector((lean * 0.75, 0.0, height * 0.7))
base = Vector((0.0, 0.0, -0.03))
middle = base.lerp(trunk_top, 0.5) + Vector((-lean * 0.25, 0.0, 0.0))
trunk = lib.Tube("trunk", [base, base + Vector((0.0, 0.0, height * 0.12)), middle, trunk_top],
                 [trunk_radius * 1.45, trunk_radius * 1.05, trunk_radius * 0.85, trunk_radius * 0.55], sides=14, steps=5)
parts.append(trunk)
for index in range(root_count):
    around = 2.0 * math.pi * index / max(root_count, 1) + rng.uniform(-0.3, 0.3)
    out = Vector((math.cos(around), math.sin(around), 0.0))
    parts.append(lib.Tube("root%d" % index, [Vector((0.0, 0.0, height * 0.09)) + out * trunk_radius * 0.4,
                                             out * trunk_radius * 1.6 + Vector((0.0, 0.0, height * 0.02)),
                                             out * trunk_radius * 2.5 + Vector((0.0, 0.0, -0.02))],
                          [trunk_radius * 0.55, trunk_radius * 0.42, trunk_radius * 0.3], sides=10, steps=4))

leaf_parts = []
if kind == "round":
    leaf_parts.append(lib.Ellipsoid("canopy", tuple(centre), (canopy * 0.66, canopy * 0.62, canopy * 0.56)))
    for index in range(puffs):
        around = golden * index + rng.uniform(-0.3, 0.3)
        rise = -0.35 + 1.2 * index / max(puffs - 1, 1)
        reach = canopy * rng.uniform(0.64, 0.76) * math.cos(rise * 0.9)
        spot = centre + Vector((math.cos(around) * reach, math.sin(around) * reach, math.sin(rise) * canopy * 0.5))
        size = canopy * rng.uniform(0.4, 0.5)
        leaf_parts.append(lib.Ellipsoid("puff%d" % index, tuple(spot), (size, size, size * 0.86)))
    for index in range(branch_count):
        around = 2.0 * math.pi * index / max(branch_count, 1) + rng.uniform(-0.4, 0.4)
        start = base.lerp(trunk_top, 0.62)
        end = centre + Vector((math.cos(around) * canopy * 0.5, math.sin(around) * canopy * 0.5, canopy * 0.05))
        bend = start.lerp(end, 0.5) + Vector((0.0, 0.0, canopy * 0.12))
        parts.append(lib.Tube("branch%d" % index, [start, bend, end],
                              [trunk_radius * 0.6, trunk_radius * 0.45, trunk_radius * 0.32], sides=10, steps=4))
else:
    # A pine: tiers from wide at the bottom to a point, each a drooping skirt.
    bottom = height * 0.3
    for index in range(puffs):
        share = index / float(max(puffs, 1))
        tier_z = bottom + (height - bottom) * share * 0.86
        width = canopy * (1.0 - share * 0.72)
        tier_height = (height - bottom) / max(puffs, 1) * 1.25
        spot = Vector((lean * (tier_z / height), 0.0, tier_z))
        leaf_parts.append(lib.Lathe("tier%d" % index,
                                    [(0.0, -tier_height * 0.15), (width, -tier_height * 0.05), (width * 0.92, tier_height * 0.08),
                                     (width * 0.45, tier_height * 0.55), (0.0, tier_height * 1.0)],
                                    tuple(spot), sides=24, ribs=(7 + index % 2, 0.08)))
parts += leaf_parts


class Skirt:
    """A pine tier's distance: a cone's, soft and scalloped (the Lathe's
    ribs) -- the field the mesh is projected onto."""

    def __init__(self, lathe):
        self.lathe = lathe
        self.name = lathe.name
        self.kind = "skirt"
        self.bone = ""
        profile = lathe.profile
        self.width = profile[1][0]
        self.bottom = profile[1][1]
        self.top = profile[-1][1]
        self.ribs = lathe.ribs

    def build(self, bm):
        self.lathe.build(bm)

    def sdf(self, points):
        local = points - np.array(self.lathe.centre)
        radial = np.linalg.norm(local[:, :2], axis=1)
        angle = np.arctan2(local[:, 1], local[:, 0])
        scallop = 1.0 + self.ribs[1] * np.cos(self.ribs[0] * angle)
        share = np.clip((local[:, 2] - self.bottom) / max(self.top - self.bottom, 1e-6), 0.0, 1.0)
        radius = self.width * scallop * (1.0 - share) ** 0.9
        side = (radial - radius) * 0.8
        below = self.bottom - local[:, 2]
        above = local[:, 2] - self.top
        # A rim never thinner than the voxels can hold: the corners are soft.
        return lib._smooth_max(np.stack([side, below, above], axis=0), voxel * 0.8)

    def param(self, points):
        return np.zeros(len(points))


if kind != "round":
    parts = [part if not isinstance(part, lib.Lathe) else Skirt(part) for part in parts]
    leaf_parts = [part for part in parts if isinstance(part, Skirt)]

# The colour borders' cuts add about a fifth.
body, field = lib.fuse(name, parts, voxel, budget=lib.share_of(budget, 0.78), symmetric=False, blend=voxel * 2.0)
regions = lib.Regions(parts, surface=field)
leaf_names = [part.name for part in leaf_parts]
rules = [
    {"color": "leaves", "parts": leaf_names},
    {"color": "leaves_dark", "parts": leaf_names, "facing": (0.0, 0.0, -1.0), "min": 0.4, "wobble": canopy * 0.015, "scale": canopy * 0.3},
]
if kind == "round":
    # Each puff lit on its crown (a pine's skirts slope at about the border's
    # angle, so there it would read as camouflage: its tiers stay one green).
    rules.append({"color": "leaves_light", "parts": leaf_names, "facing": (0.0, 0.0, 1.0), "min": 0.55, "wobble": canopy * 0.02, "scale": canopy * 0.3})
counts = lib.paint(body, regions, rules, palette, "bark")
lib.write_colors(body)
uvs = zigame.stage("uvs", {"object": body.name})
lib.static_prop(body)
body["zigame_static"] = not sway

rig = None
clips = []
if sway:
    top = height
    split = trunk_top.z * 0.45
    bones = [
        ("trunk", (0.0, 0.0, 0.0), (middle.x * 0.6, 0.0, split), None, False),
        ("trunk2", (middle.x * 0.6, 0.0, split), tuple(trunk_top), "trunk", True),
        ("canopy", tuple(trunk_top), (trunk_top.x, 0.0, top), "trunk2", True),
    ]
    rig = lib.build_armature(p.get("rig_name") or (name + "Rig"), bones)
    # Weights by height, never by heat: the bark follows the trunk, the canopy
    # its bone, a smooth hand-over between.
    bpy.ops.object.select_all(action="DESELECT")
    body.parent = rig
    modifier = body.modifiers.new("Armature", "ARMATURE")
    modifier.object = rig
    groups = {bone: body.vertex_groups.new(name=bone) for bone, *_rest in bones}

    def smooth(edge0, edge1, value):
        amount = min(max((value - edge0) / max(edge1 - edge0, 1e-6), 0.0), 1.0)
        return amount * amount * (3.0 - 2.0 * amount)

    low_hand = (split * 0.6, split * 1.3)
    high_hand = (trunk_top.z - canopy * 0.6, trunk_top.z - canopy * 0.1) if kind == "round" else (height * 0.55, height * 0.8)
    for vertex in body.data.vertices:
        z = vertex.co.z
        upper = smooth(low_hand[0], low_hand[1], z)
        crown = smooth(high_hand[0], high_hand[1], z)
        weights = {"trunk": 1.0 - upper, "trunk2": upper * (1.0 - crown), "canopy": upper * crown}
        for bone, weight in weights.items():
            if weight > 0.001:
                groups[bone].add([vertex.index], weight, "REPLACE")
    period = float(p.get("sway_seconds", 2.6))
    frames = max(int(round(period * fps)), 2)

    def pose_sway(poser, t):
        wave = 2.0 * math.pi * t
        poser.follow("trunk", Matrix.Rotation(math.radians(sway_degrees * 0.3 * math.sin(wave)), 3, "Y")
                     @ Matrix.Rotation(math.radians(sway_degrees * 0.15 * math.sin(wave * 2.0 + 0.6)), 3, "X"))
        poser.follow("trunk2", Matrix.Rotation(math.radians(sway_degrees * 0.5 * math.sin(wave - 0.5)), 3, "Y")
                     @ Matrix.Rotation(math.radians(sway_degrees * 0.25 * math.sin(wave * 2.0)), 3, "X"))
        poser.follow("canopy", Matrix.Rotation(math.radians(sway_degrees * 0.6 * math.sin(wave - 1.0)), 3, "Y")
                     @ Matrix.Rotation(math.radians(sway_degrees * 0.3 * math.sin(wave + 1.7)), 3, "Z"),
                     scale=(1.0, 1.0, 1.0 + 0.012 * math.sin(wave * 2.0)))

    lib.bake_clip(rig, "sway", frames, pose_sway)
    clips.append({"name": "sway", "frames": frames, "seconds": round(frames / float(fps), 3)})
    lib.clear_pose(rig)
    bpy.context.view_layer.update()

zigame.result(lib.prop_result(body, zigame.job, {"regions": counts, "kind": "tree", "shape": kind, "seed": seed,
                                                 "clips": clips, "leaf_parts": len(leaf_parts)}, rig=rig, budget=budget))
