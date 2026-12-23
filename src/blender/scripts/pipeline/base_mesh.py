# Stage: base mesh. A stylized humanoid from a parameter set — a vertex
# skeleton with a Skin modifier (manifold by construction, one piece,
# symmetric because the skeleton is), subdivided and smoothed. Landmarks are
# kept on the object (`zigame_landmarks`) for the rig stage.
#
# params:
#   name: string = "Hero" -- the object's name in the file
#   height: number(>0) = 1.75 -- the whole figure (m)
#   head_size: number(>0) = 0.26 -- the head's height (m)
#   shoulder_width: number(>0) = 0.44 -- across the shoulders (m)
#   hip_width: number(>0) = 0.34 -- across the hips (m)
#   arm_length: number(>0) = 0.62 -- shoulder to hand (m)
#   leg_length: number(>0) = 0.85 -- hip to foot (m)
#   limb_thickness: number(>0) = 0.07 -- the limbs' radius (m)
#   subdivisions: integer(1..6) = 2 -- subdivision levels of the smoothed body
#
import math

import bmesh
import bpy
from mathutils import Vector

lib = zigame.lib
p = zigame.params
name = p.get("name", "Hero")
height = float(p.get("height", 1.75))
head_size = float(p.get("head_size", 0.26))
shoulder_width = float(p.get("shoulder_width", 0.44))
hip_width = float(p.get("hip_width", 0.34))
arm_length = float(p.get("arm_length", 0.62))
leg_length = float(p.get("leg_length", 0.85))
thick = float(p.get("limb_thickness", 0.07))
subdivisions = int(p.get("subdivisions", 2))

lib.ensure_object_mode()
lib.clear_scene()

pelvis_z = 0.52 * height
ankle_z = max(pelvis_z - leg_length, 0.05)
shoulder_z = 0.80 * height
hip_x = hip_width * 0.4
sw = shoulder_width * 0.5

# name -> (position, skin radius)
points = {
    "pelvis": (Vector((0, 0, pelvis_z)), hip_width * 0.42),
    "spine": (Vector((0, 0, 0.62 * height)), hip_width * 0.36),
    "chest": (Vector((0, 0, 0.72 * height)), shoulder_width * 0.34),
    "neck": (Vector((0, 0, 0.84 * height)), head_size * 0.22),
    "head": (Vector((0, 0, 0.84 * height + head_size * 0.55)), head_size * 0.5),
    "head_top": (Vector((0, 0, height)), head_size * 0.2),
}
for side, sign in (("L", 1.0), ("R", -1.0)):
    elbow = Vector((sign * (sw + 0.14 * arm_length), 0, shoulder_z - 0.40 * arm_length))
    wrist = Vector((sign * (sw + 0.22 * arm_length), 0, shoulder_z - 0.78 * arm_length))
    hand = Vector((sign * (sw + 0.25 * arm_length), 0, shoulder_z - 0.98 * arm_length))
    # A clavicle between the chest and the shoulder: the arm joins the torso
    # along an edge chain. Branching straight off the chest left both arms
    # as islands of their own once the shoulders were a little wider than
    # the chest's radius reached (the 5.2.2 live drive: "3 loose parts").
    points["clavicle." + side] = (Vector((sign * sw * 0.5, 0, shoulder_z + 0.01)), max(shoulder_width * 0.34 * 0.8, thick * 1.3))
    points["shoulder." + side] = (Vector((sign * sw, 0, shoulder_z)), thick * 1.05)
    points["elbow." + side] = (elbow, thick * 0.85)
    points["wrist." + side] = (wrist, thick * 0.6)
    points["hand." + side] = (hand, thick * 0.55)
    knee = Vector((sign * hip_x, 0.0, pelvis_z - 0.52 * leg_length))
    points["hip." + side] = (Vector((sign * hip_x, 0, pelvis_z - 0.05 * height)), thick * 1.35)
    points["knee." + side] = (knee, thick * 1.0)
    points["ankle." + side] = (Vector((sign * hip_x, 0, ankle_z)), thick * 0.75)
    points["toe." + side] = (Vector((sign * hip_x, -0.16, max(ankle_z - 0.03, 0.015))), thick * 0.7)

edges = [
    ("pelvis", "spine"), ("spine", "chest"), ("chest", "neck"), ("neck", "head"), ("head", "head_top"),
]
for side in ("L", "R"):
    edges += [("chest", "clavicle." + side), ("clavicle." + side, "shoulder." + side), ("shoulder." + side, "elbow." + side),
              ("elbow." + side, "wrist." + side), ("wrist." + side, "hand." + side),
              ("pelvis", "hip." + side), ("hip." + side, "knee." + side),
              ("knee." + side, "ankle." + side), ("ankle." + side, "toe." + side)]

mesh = bpy.data.meshes.new(name + "Mesh")
obj = bpy.data.objects.new(name, mesh)
bpy.context.scene.collection.objects.link(obj)
bm = bmesh.new()
skin_layer = bm.verts.layers.skin.verify()
verts = {}
for key, (position, radius) in points.items():
    vert = bm.verts.new(position)
    vert[skin_layer].radius = (radius, radius)
    vert[skin_layer].use_root = key == "pelvis"
    verts[key] = vert
bm.verts.index_update()
for a, b in edges:
    bm.edges.new((verts[a], verts[b]))
bm.to_mesh(mesh)
bm.free()

lib.set_active(obj)
skin = obj.modifiers.new("Skin", "SKIN")
skin.use_smooth_shade = True
skin.use_x_symmetry = True
subdivision = obj.modifiers.new("Subdivision", "SUBSURF")
subdivision.levels = subdivisions
subdivision.render_levels = subdivisions
bpy.ops.object.modifier_apply(modifier=skin.name)
bpy.ops.object.modifier_apply(modifier=subdivision.name)
bpy.ops.object.shade_smooth()

# Landmarks the rig stage fits bones to.
obj["zigame_landmarks"] = {key: [round(v, 5) for v in position] for key, (position, _) in points.items()}
obj["zigame_params"] = dict(p)

low, high = lib.world_bounds(obj)
zigame.result({
    "ok": True,
    "object": obj.name,
    "vertices": len(mesh.vertices),
    "polygons": len(mesh.polygons),
    "triangles": sum(len(poly.vertices) - 2 for poly in mesh.polygons),
    "height": round(high.z - low.z, 4),
    "landmarks": len(points),
})
